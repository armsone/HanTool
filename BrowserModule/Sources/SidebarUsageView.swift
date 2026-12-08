import SwiftUI

/// 기존 사용량 수집기(CCMB)가 발행한 남은 사용량(%) 5칸. 값이 없으면 nil(표시는 "—").
/// 순서: Codex 주간, Claude 세션, Gemini 1, Gemini 2, Gemini 3.
@MainActor
public final class SidebarUsageStore: ObservableObject {
    public static let shared = SidebarUsageStore()
    @Published public private(set) var remaining: [Double?] = [nil, nil, nil, nil, nil]
    @Published private(set) var localRemaining: [Double?] = [nil, nil, nil]
    @Published private(set) var groqMinuteText: String = "분당 토큰: 정보 없음"

    @Published private(set) var gemini3ShowsWeekly = false

    public func update(_ values: [Double?], gemini3Weekly: Double? = nil) {
        guard values.count == 5 else { return }
        var display = values
        let weekly = values[4] == nil ? gemini3Weekly : nil
        if let weekly { display[4] = weekly }
        if display != remaining { remaining = display }
        if gemini3ShowsWeekly != (weekly != nil) { gemini3ShowsWeekly = weekly != nil }
        refreshLocalQuotas()
    }

    func refreshLocalQuotas() {
        let now = Date().timeIntervalSince1970
        let updated = [
            Self.readLocalQuota(fileName: "hasa-quota.json", now: now),
            Self.readLocalQuota(fileName: "exaone-quota.json", now: now),
            Self.readLocalQuota(fileName: "groq-quota.json", now: now)
        ]
        if updated != localRemaining { localRemaining = updated }
        let minuteText = Self.readGroqMinuteStatus(now: now)
        if minuteText != groqMinuteText { groqMinuteText = minuteText }
    }

    private struct LocalQuotaSnapshot: Decodable {
        let observedAt: Double
        let validUntil: Double
        let remaining: Double
    }

    private static func readLocalQuota(fileName: String, now: TimeInterval) -> Double? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("hasa-agent", isDirectory: true)
            .appendingPathComponent(fileName, isDirectory: false)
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

    private static let minuteTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static func readGroqMinuteStatus(now: TimeInterval) -> String {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("hasa-agent", isDirectory: true)
            .appendingPathComponent("groq-minute-quota.json", isDirectory: false)
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(LocalQuotaSnapshot.self, from: data),
              snapshot.observedAt.isFinite,
              snapshot.validUntil.isFinite,
              snapshot.remaining.isFinite,
              snapshot.validUntil >= snapshot.observedAt,
              (0...100).contains(snapshot.remaining) else {
            return "분당 토큰: 정보 없음"
        }
        let pct = Int(min(max(snapshot.remaining, 0), 100))
        let timeText = minuteTimeFormatter.string(from: Date(timeIntervalSince1970: snapshot.observedAt))
        let isStale = snapshot.observedAt > now || snapshot.validUntil <= now
        return isStale
            ? "분당 토큰: \(pct)% (\(timeText), 만료됨)"
            : "분당 토큰: \(pct)% (\(timeText))"
    }
}

private let sidebarUsageRows: [(full: String, short: String, url: URL)] = [
    ("Codex 주간", "CX", URL(string: "https://chatgpt.com/codex/settings/usage")!),
    ("Claude 세션", "CL", URL(string: "https://claude.ai/settings/usage")!),
    ("Gemini 1", "G1", URL(string: "https://gemini.google.com/usage")!),
    ("Gemini 2", "G2", URL(string: "https://gemini.google.com/usage")!),
    ("Gemini 3", "G3", URL(string: "https://gemini.google.com/usage")!),
    ("HASA", "HS", URL(string: "https://open.hasa.re.kr/account/dev-keys")!),
    ("EXAONE", "EX", URL(string: "https://docs.exaone.ai/ko/docs/rate-limits")!),
    ("Groq", "GQ", URL(string: "https://console.groq.com/settings/limits")!)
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
                    store.refreshLocalQuotas()
                }
            } label: {
                HStack(spacing: 0) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .font(.system(size: 9, weight: .regular))
                        .foregroundColor(palette.mutedColor)
                        .frame(width: isCompact ? SidebarMetrics.menuIconColumnCenter * 2 : 55)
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
                        let value = isLocal
                            ? store.localRemaining[index - store.remaining.count]
                            : store.remaining[index]
                        let percentText = sidebarUsagePercentText(value, isLocal: isLocal)
                        let row = sidebarUsageRows[index]
                        let weekly = index == 4 && store.gemini3ShowsWeekly
                        let label = weekly ? "Gemini 3 주간" : row.full
                        let groqTooltip = row.short == "GQ"
                            ? "최근 확인한 일일 호출 잔여량: \(value == nil ? "정보 없음" : percentText)\n\(store.groqMinuteText)"
                            : nil
                        Button {
                            onOpenURL(row.url)
                        } label: {
                            if isCompact {
                                HStack(spacing: 4) {
                                    Text(weekly ? "3주" : row.short)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .frame(width: 16, alignment: .leading)
                                    // 퍼센트 열은 왼쪽 고정 시작점(라벨과의 간격 일정), 100%까지 잘리지 않는 폭
                                    Text(percentText)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .monospacedDigit()
                                        .frame(width: 30, alignment: .leading)
                                }
                                .frame(width: SidebarMetrics.menuIconColumnCenter * 2, height: 17)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .font(.system(size: 9, weight: .regular))
                                .foregroundColor(palette.textColor)
                                .contentShape(Rectangle())
                            } else {
                                HStack(spacing: 6) {
                                    Text(label)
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
                        .accessibilityLabel("\(label) 남은 사용량")
                        .accessibilityValue(value == nil ? "정보 없음" : percentText)
                        .help(groqTooltip ?? (weekly ? label : ""))
                    }
                }
                .padding(.horizontal, isCompact ? 0 : 10)
                .padding(.bottom, 8)
            }
        }
        .onAppear {
            store.refreshLocalQuotas()
        }
    }
}
