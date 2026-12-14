import Foundation

internal enum ExaoneHistory {
    private static let defaultsKey = "exaoneHistory.observations.v1"

    private struct Observation: Codable {
        let observedAt: Date
        let left: Int
        let total: Int
        let validUntil: Date?

        init(observedAt: Date, left: Int, total: Int, validUntil: Date?) {
            self.observedAt = observedAt
            self.left = left
            self.total = total
            self.validUntil = validUntil
        }
    }

    private static let koreanTimeZone: TimeZone = {
        TimeZone(identifier: "Asia/Seoul") ?? TimeZone(secondsFromGMT: 9 * 60 * 60)!
    }()

    private static let koreanCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = koreanTimeZone
        return calendar
    }()

    static func samples(recording snapshot: EXAONEQuotaSnapshot?, now: Date = Date()) -> [UsageConsumptionSample] {
        if let snapshot = snapshot, !snapshot.isExpired(at: now) {
            record(snapshot, now: now)
        }
        // Server 24h history wins; never merged with local observations so
        // the same interval is not counted twice.
        if let snapshot = snapshot, !snapshot.serverHistory.isEmpty {
            let cutoff = now.addingTimeInterval(-24 * 60 * 60)
            let limit = now.addingTimeInterval(60)
            let server = snapshot.serverHistory.filter { $0.at >= cutoff && $0.at <= limit }
            if !server.isEmpty { return server.sorted { $0.at > $1.at } }
        }
        return makeSamples(from: load())
    }

    private static func record(_ snapshot: EXAONEQuotaSnapshot, now: Date) {
        var observations = load()
        if let latest = observations.last, snapshot.observedAt < latest.observedAt {
            return
        }

        observations.removeAll { $0.observedAt == snapshot.observedAt }
        observations.append(Observation(observedAt: snapshot.observedAt,
                                        left: snapshot.left,
                                        total: snapshot.total,
                                        validUntil: snapshot.validUntil))
        observations.sort { $0.observedAt < $1.observedAt }

        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        observations.removeAll { $0.observedAt < cutoff }
        save(observations)
    }

    private static func makeSamples(from observations: [Observation]) -> [UsageConsumptionSample] {
        guard observations.count > 1 else { return [] }

        var samples: [UsageConsumptionSample] = []
        for index in 1..<observations.count {
            let previous = observations[index - 1]
            let current = observations[index]

            guard current.observedAt > previous.observedAt else { continue }
            guard koreanCalendar.isDate(previous.observedAt, inSameDayAs: current.observedAt) else { continue }
            guard previous.total == current.total,
                  previous.validUntil == current.validUntil else { continue }

            let decrease = previous.left - current.left
            guard decrease > 0 else { continue }
            samples.append(UsageConsumptionSample(at: current.observedAt, amount: Double(decrease)))
        }
        return Array(samples.reversed())
    }

    private static func load() -> [Observation] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let observations = try? JSONDecoder().decode([Observation].self, from: data) else {
            return []
        }
        return observations.sorted { $0.observedAt < $1.observedAt }
    }

    private static func save(_ observations: [Observation]) {
        guard let data = try? JSONEncoder().encode(observations) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}
