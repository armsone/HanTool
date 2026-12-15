import Foundation

internal enum ExaoneHistory {
    static func samples(recording snapshot: EXAONEQuotaSnapshot?, now: Date = Date()) -> [UsageConsumptionSample] {
        guard let snapshot, !snapshot.serverHistory.isEmpty else { return [] }
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        let limit = now.addingTimeInterval(60)
        return snapshot.serverHistory
            .filter { $0.at >= cutoff && $0.at <= limit }
            .sorted { $0.at > $1.at }
    }
}
