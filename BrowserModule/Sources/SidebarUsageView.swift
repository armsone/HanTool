import SwiftUI

/// 기존 사용량 수집기(CCMB)가 발행한 남은 사용량(%) 4칸과 로컬 EXAONE 잔여율 1칸. 값이 없으면 nil(표시는 "—").
/// 순서: Codex 주간, Claude 세션, Gemini 1, Gemini 2, EXAONE.
@MainActor
public final class SidebarUsageStore: ObservableObject {
    public static let shared = SidebarUsageStore()
    @Published public private(set) var remaining: [Double?] = [nil, nil, nil, nil]
    @Published private(set) var exaoneRemaining: Double?
    private var hasRuntimeExaone = false

    public func update(_ values: [Double?]) {
        guard values.count >= 4 else { return }
        let base = Array(values.prefix(4))
        if base != remaining { remaining = base }
        if values.count >= 5 {
            let runtimeExaone = values[4]
            hasRuntimeExaone = true
            if exaoneRemaining != runtimeExaone { exaoneRemaining = runtimeExaone }
            return
        }
        hasRuntimeExaone = false
        refreshExaoneQuota()
    }

    func refreshExaoneQuota() {
        if hasRuntimeExaone {
            return
        }
        let now = Date().timeIntervalSince1970
        let updated = Self.readExaoneQuota(now: now)
        if updated != exaoneRemaining { exaoneRemaining = updated }
    }

    private struct LocalQuotaSnapshot: Decodable {
        let observedAt: Double
        let validUntil: Double
        let remaining: Double
    }

    private static func readExaoneQuota(now: TimeInterval) -> Double? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("exaone-agent", isDirectory: true)
            .appendingPathComponent("exaone-quota.json", isDirectory: false)
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(LocalQuotaSnapshot.self, from: data),
              snapshot.observedAt.isFinite,
              snapshot.validUntil.isFinite,
              snapshot.remaining.isFinite,
              snapshot.observedAt <= now,
              snapshot.validUntil > now,
              snapshot.validUntil >= snapshot.observedAt,
              (0...100).contains(snapshot.remaining) else {
            return nil
        }
        return snapshot.remaining
    }

}

private let sidebarUsageRows: [(full: String, short: String, url: URL)] = [
    ("Codex 주간", "CX", URL(string: "https://chatgpt.com/codex/settings/usage")!),
    ("Claude 세션", "CL", URL(string: "https://claude.ai/settings/usage")!),
    ("Gemini 1", "G1", URL(string: "https://gemini.google.com/usage")!),
    ("Gemini 2", "G2", URL(string: "https://gemini.google.com/usage")!),
    ("EXAONE", "EX", URL(string: "https://docs.exaone.ai/ko/docs/rate-limits")!)
]

private func sidebarUsagePercentText(_ value: Double?, isLocal: Bool) -> String {
    guard let value, value.isFinite else { return "—" }
    let clamped = min(max(value, 0), 100)
    if isLocal {
        return "\(Int(clamped))%"
    }
    return "\(Int(clamped.rounded()))%"
}

/// 얇은(3pt) 진행 막대: 은은한 트랙 + 현재 테마 accent 채움.
private struct SidebarUsageBar: View {
    let fraction: Double
    @Environment(\.bkPalette) private var palette

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(palette.borderColor.opacity(0.45))
                Capsule()
                    .fill(palette.accentColor)
                    .frame(width: geo.size.width * CGFloat(min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

/// 사이드바 남은 사용량: 모든 모드 공통 저장된 펼침 상태, 같은 고정 높이 header(26) · rows(17).
struct SidebarUsageSection: View {
    @ObservedObject private var store = SidebarUsageStore.shared
    @Environment(\.bkPalette) private var palette
    @AppStorage("SidebarUsageCompactExpanded", store: HTDBrowserDefaults.standard) private var isExpanded = false
    var isCompact: Bool = false
    var onOpenURL: (URL) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                isExpanded.toggle()
                if isExpanded {
                    store.refreshExaoneQuota()
                }
            } label: {
                HStack(spacing: 0) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9, weight: .regular))
                        .foregroundColor(palette.mutedColor)
                        .frame(width: isCompact ? SidebarMetrics.compactRailWidth : 55)
                    if !isCompact {
                        Text("남은 사용량")
                            .font(.system(size: 12, weight: .regular))
                            .foregroundColor(palette.textColor)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "남은 사용량 숨기기" : "남은 사용량 보기")
            .accessibilityLabel("남은 사용량 \(isExpanded ? "접기" : "펼치기")")
            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(0..<sidebarUsageRows.count, id: \.self) { index in
                        let isLocal = index >= store.remaining.count
                        let rawValue = isLocal
                            ? store.exaoneRemaining
                            : store.remaining[index]
                        let value = rawValue.flatMap { $0.isFinite ? $0 : nil }
                        let percentText = sidebarUsagePercentText(value, isLocal: isLocal)
                        let row = sidebarUsageRows[index]
                        let valueDescription = value == nil ? "정보 없음" : percentText
                        Button {
                            onOpenURL(row.url)
                        } label: {
                            if isCompact {
                                HStack(spacing: 2) {
                                    // 양쪽 Spacer로 라벨과 퍼센트를 46pt 레일 안에서 한 덩어리로 중앙 정렬한다.
                                    Spacer(minLength: 0)
                                    Text(row.short)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .frame(width: 13, alignment: .leading)
                                    // 퍼센트는 오른쪽 정렬하고, 100%도 25pt 열 안에 들어오게 한다.
                                    Text(percentText)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .monospacedDigit()
                                        .frame(width: 25, alignment: .trailing)
                                    Spacer(minLength: 0)
                                }
                                .frame(width: SidebarMetrics.compactRailWidth, height: 17)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .font(.system(size: 9, weight: .regular))
                                .foregroundColor(palette.textColor)
                                .contentShape(Rectangle())
                            } else {
                                HStack(spacing: 6) {
                                    Text(row.full)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .frame(width: 66, alignment: .leading)
                                    SidebarUsageBar(fraction: min(max(value ?? 0, 0), 100) / 100)
                                    Text(percentText)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .monospacedDigit()
                                        .frame(width: 50, alignment: .trailing)
                                }
                                .frame(height: 17)
                                .font(.system(size: 11, weight: .regular))
                                .foregroundColor(palette.textColor)
                                .contentShape(Rectangle())
                            }
                        }
                        .buttonStyle(.plain)
                        .help("\(row.full) 남은 사용량: \(valueDescription)")
                        .accessibilityLabel("\(row.full) 남은 사용량")
                        .accessibilityValue(valueDescription)
                    }
                }
                .padding(.horizontal, isCompact ? 0 : 10)
                .padding(.bottom, 8)
            }
        }
        .onAppear {
            store.refreshExaoneQuota()
        }
    }
}
