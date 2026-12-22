import Foundation

// MARK: - Content traits of the candidate list
//
// Rules about WHAT a list entry is, applied identically to every page. They read only the facts the page itself reports
// about its own players (each player's current address, the length its <video> element reports once its metadata is
// loaded, the whole-video length the page announces through standard metadata). They never read an address, a host or a
// site name, and they only act when the facts clearly contradict "this is the page's video"; a page without such a
// contradiction (a short clip, a silent or still video, a plain file link) is left exactly as it was.
//
//   R1 player switch   one player (same <video> element) reported two addresses and one is far longer: the short one was
//                      the lead-in (intro, ad, teaser) the player played before it switched to the real video.
//   R2 announced length the page announces a whole-video length and an address matching it exists: other players on the
//                      page that are far shorter are previews or other clips, not this page's video.
//   R3 lead-in only    the page announces a long video but the only player address known is a very short clip (the
//                      switch has not happened yet): that clip is not the page's video. It is listed, not saved, and the
//                      list refreshes by itself when the player switches.
// The same announced length is later handed to the finished file's check (`directExpectation`), which refuses a file
// clearly shorter than the video the page announced.

struct MediaListVerdict: Equatable {
    /// Not listed and never saved (the lead-in of a player that switched, a preview next to the page's video).
    var hidden: [String: String] = [:]
    /// Listed but not savable yet, with the reason.
    var blocked: [String: String] = [:]
    /// One line for the candidate panel.
    var note: String?

    func refusal(for id: String) -> String? { hidden[id] ?? blocked[id] }
}

enum MediaTraits {
    /// Clips up to this length can be a player's lead-in.
    static let leadInMax = 90.0
    /// The announced length must be at least this long (and ten times the clip) for a lone short clip to be refused.
    static let announcedMinForLeadIn = 300.0
    /// Shortest announced length that is trusted as "a whole video".
    static let announcedMin = 120.0

    private static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    private static func matches(_ d: Double, announced: Double) -> Bool { abs(d - announced) <= max(5, announced * 0.03) }

    static func evaluate(candidates: [MediaCandidate], declaredDuration: Double?) -> MediaListVerdict {
        var v = MediaListVerdict()
        // Only the page's own players report a length; plain file links and streams are judged by nothing here.
        let players = candidates.filter { $0.supported && $0.observationSource == .element }
        guard players.count > 0 else { return v }
        let announced = declaredDuration.flatMap { $0 >= announcedMin ? $0 : nil }
        var notes: [String] = []

        // R1: one player, several addresses with known lengths: the far shorter ones were its lead-in.
        var groups: [String: [MediaCandidate]] = [:]
        for c in players { if let id = c.domElementId { groups[id, default: []].append(c) } }
        for (_, group) in groups where group.count > 1 {
            let known = group.filter { ($0.reportedDuration ?? 0) > 0 }
            guard let longest = known.max(by: { ($0.reportedDuration ?? 0) < ($1.reportedDuration ?? 0) }),
                  let longDur = longest.reportedDuration, longDur >= announcedMin else { continue }
            for c in known where c.id != longest.id {
                guard let d = c.reportedDuration, d <= leadInMax, d < longDur * 0.25 else { continue }
                v.hidden[c.id] = "같은 플레이어에서 더 긴 영상(\(clock(longDur)))이 재생되고 있어, 먼저 나온 짧은 영상(\(clock(d)))은 소개·예고로 보고 저장 대상에서 제외했습니다."
            }
        }

        // R2: an address matching the announced length exists: far shorter players are previews or other clips.
        if let announced {
            let remaining = players.filter { v.hidden[$0.id] == nil }
            if remaining.contains(where: { ($0.reportedDuration).map { matches($0, announced: announced) } ?? false }) {
                for c in remaining {
                    guard let d = c.reportedDuration, d > 0, !matches(d, announced: announced), d < announced * 0.5 else { continue }
                    v.hidden[c.id] = "페이지가 알린 영상 길이(\(clock(announced)))보다 훨씬 짧은 영상(\(clock(d)))이라 미리보기나 다른 영상으로 보고 제외했습니다."
                }
            }
            // R3: nothing matches yet and the only known players are tiny lead-ins.
            let alive = players.filter { v.hidden[$0.id] == nil }
            let anyMatch = alive.contains { ($0.reportedDuration).map { matches($0, announced: announced) } ?? false }
            if !anyMatch, announced >= announcedMinForLeadIn {
                for c in alive {
                    guard let d = c.reportedDuration, d > 0, d <= leadInMax, d * 10 <= announced else { continue }
                    v.blocked[c.id] = "페이지가 알린 영상 길이(\(clock(announced)))보다 훨씬 짧은 영상(\(clock(d)))이라 소개·예고로 보여 저장하지 않습니다. 플레이어가 본편으로 바뀌면 목록이 자동으로 갱신됩니다."
                }
            }
        }

        if !v.hidden.isEmpty { notes.append("본편이 아닌 짧은 영상 \(v.hidden.count)개는 목록에서 제외했습니다.") }
        if !v.blocked.isEmpty { notes.append("소개 영상으로 보이는 항목은 본편으로 바뀐 뒤에 저장할 수 있습니다.") }
        if let announced, !notes.isEmpty { notes.insert("페이지가 알린 영상 길이는 \(clock(announced))입니다.", at: 0) }
        v.note = notes.isEmpty ? nil : notes.joined(separator: " ")
        return v
    }

    /// What the page announces about THIS video, for the finished file's check; nil when it does not clearly apply:
    /// the entry must not be refused, and either its own reported length matches the announced one, or it is the only
    /// player the page has (a length from a different video on the page must never be applied to it).
    static func expectation(for c: MediaCandidate, in candidates: [MediaCandidate], declaredDuration: Double?,
                            verdict: MediaListVerdict) -> DirectFileExpectation? {
        guard let announced = declaredDuration, announced >= announcedMin, verdict.refusal(for: c.id) == nil else { return nil }
        if let d = c.reportedDuration, d > 0 { return matches(d, announced: announced) ? DirectFileExpectation(expectedDuration: announced) : nil }
        let others = candidates.filter { $0.id != c.id && $0.supported && $0.observationSource == .element && verdict.hidden[$0.id] == nil }
        return others.isEmpty && c.observationSource == .element ? DirectFileExpectation(expectedDuration: announced) : nil
    }
}
