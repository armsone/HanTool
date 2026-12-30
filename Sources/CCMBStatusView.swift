import AppKit
import HTTCCMB
import HTTHTDCore
import SwiftUI
import HTTThemeCore

public struct CCMBStatusView: View {
    @ObservedObject private var integration = CCMBIntegration.shared
    private let initiallyExpandedOptions: Bool
    private let onOpenSettings: (() -> Void)?

    public init(initiallyExpandedOptions: Bool = false, onOpenSettings: (() -> Void)? = nil) {
        self.initiallyExpandedOptions = initiallyExpandedOptions
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()
            GeometryReader { proxy in
                let contentWidth = min(1600, max(320, proxy.size.width - 32))
                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 14) {
                            if integration.isEnabled && !isNASUnconfigured {
                                connectionErrorBanner
                            }
                            statusBodyView(width: contentWidth)
                            optionsSection
                                .id("ccmb-inline-options")
                        }
                        .padding(16)
                        .frame(width: contentWidth + 32, alignment: .topLeading)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .onAppear {
                        if initiallyExpandedOptions {
                            scrollProxy.scrollTo("ccmb-inline-options", anchor: .top)
                        }
                    }
                    .onChange(of: initiallyExpandedOptions) { _, newValue in
                        if newValue {
                            scrollProxy.scrollTo("ccmb-inline-options", anchor: .top)
                        }
                    }
                }
            }
        }
        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        .background(.httPaper)
    }

    @ViewBuilder
    private var headerView: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("서버 현황")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(.primary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(.httCard)
    }

    private var isNASUnconfigured: Bool {
        integration.effectiveDataSource == CCMBIntegration.sourceNAS &&
        integration.effectiveServerTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private var connectionErrorBanner: some View {
        if integration.dataSource == CCMBIntegration.sourceNAS {
            switch integration.connectionState {
            case .failed(let message):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.httDanger)
                    Text("연결 오류: \(message)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.httDanger)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("다시 확인") {
                        integration.checkConnection()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(.httCard)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            case .connected(let authenticated, _) where !authenticated:
                HStack(spacing: 8) {
                    Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                        .foregroundStyle(.httWarn)
                    Text(integration.hasCustomTarget
                         ? "인증이 필요합니다. 사용자 지정 NAS 주소의 로그인 상태를 확인하세요."
                         : "인증이 필요합니다. 앱 설정의 ‘놀이터’에서 로그인하세요.")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.httWarn)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !integration.hasCustomTarget {
                        Button("앱 설정 열기") {
                            HTDHostExport.shared.openPlaygroundSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(.httCard)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            default:
                EmptyView()
            }
        }
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.httMuted)
                Text("연결 및 표시 옵션")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.httMuted)
            }
            CCMBInlineOptionsView()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.httCard)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func statusBodyView(width: CGFloat) -> some View {
        if !integration.isEnabled {
            VStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.system(size: 28))
                    .foregroundStyle(.httMuted)
                Text("서버 현황 모니터링이 꺼져 있습니다.")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.httMuted)
                Button("모니터링 켜기") {
                    integration.setEnabled(true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
            }
            .frame(maxWidth: .infinity)
            .padding(24)
            .background(.httCard)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        } else if isNASUnconfigured {
            VStack(spacing: 10) {
                Image(systemName: "network.slash")
                    .font(.system(size: 28))
                    .foregroundStyle(.httMuted)
                Text("놀이터에 로그인하지 않았습니다. 앱 설정의 ‘놀이터’에서 로그인하세요.")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.httMuted)
                Button("놀이터 설정 열기") {
                    HTDHostExport.shared.openPlaygroundSettings()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity)
            .padding(24)
            .background(.httCard)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            HTTCCMBInlineDashboard(width: width)
                .id("\(integration.isEnabled)-\(integration.effectiveDataSource)-\(integration.effectiveServerTarget)-\(integration.runtimeGeneration)")
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}
