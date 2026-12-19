import Foundation

/// 기사와 댓글 맥락을 바탕으로 추천 댓글 프롬프트를 만들고,
/// 모델이 반환한 응답을 안전한 댓글 목록으로 해석한다.
internal enum CommentSuggestionPrompt {

    private static let maxSuggestions = 4
    private static let defaultMedianLength = 16

    /// 모델 세션에 전달할 작성 지침.
    static let instructions = """
    글을 읽은 독자 입장에서 서로 다른 자연스러운 댓글 네 개를 제안하세요. 앞 두 개(1·2번)는 기본 길이로 구체적 공감과 관련 질문을, 뒤 두 개(3·4번)는 앞 두 개보다 약 1.5배 긴 길이로 구체적 감상과 응원·의견을 작성하세요.
    한국어 댓글은 다른 댓글이 반말이더라도 절대 따라하지 말고 반드시 정중하고 부드러운 자연스러운 해요체나 합니다체 존댓말로 끝내세요. 질문도 예외 없이 존댓말로 작성하세요.
    우호적이고 부드러운 말투와 공감보다도 존댓말 사용을 최우선으로 지키고, 비꼼·공격·훈계는 피하세요.
    고민이나 안 좋은 소식에는 과장된 칭찬이나 억지 웃음 대신 차분하게 공감하세요.
    게시글과 기존 댓글의 언어와 글자 수, 분위기만 참고하고, 한국어 말투와 어미는 반드시 정중한 존댓말로 작성하세요.
    댓글은 상대방의 글에 내가 적는 것이므로 시점과 시제를 정확히 구분하세요. 원글의 '나/저'나 생략된 주어는 원글 작성자이며, 당신은 글을 읽고 글쓴이에게 직접 우호적으로 반응하는 별개 독자입니다.
    원글이나 다른 댓글의 경험·감정·행동·소유·과거를 내 것처럼 쓰지 말고, 경험 없는 독자도 할 수 있는 자연스러운 공감과 질문·감상을 적으세요.
    과거 경험·현재 상황·앞으로의 계획에 알맞은 시제를 쓰고, 이미 한 일을 앞으로 하라고 하거나 아직 안 한 일을 어땠냐고 묻지 마세요.
    본문 내용만 바탕으로 작성하되 정보가 부족하면 추측하지 말고, 원문에 이미 답이 나온 질문은 반복하지 마세요.
    기존 댓글을 그대로 복사하지 말고, 개인정보는 빼고 이전 추천과 겹치지 않게 새로 작성하세요.
    번호나 레이블 접두사 없이 바로 게시할 수 있는 자연스러운 한 문장씩만 작성하세요.
    """

    struct LengthGuidance: Equatable {
        let median: Int
        let minLength: Int
        let maxLength: Int
        let targetWordCountDescription: String
        let extendedMedian: Int
        let extendedMinLength: Int
        let extendedMaxLength: Int
        let extendedTargetWordCountDescription: String
    }

    private static func wordCountDescription(for targetLength: Int) -> String {
        switch targetLength {
        case ...8:
            return "1~2어절"
        case ...15:
            return "2~3어절"
        case ...25:
            return "3~5어절"
        default:
            return "4~7어절"
        }
    }

    /// 표본 댓글의 사용자 글자 수(공백 포함, 이모지/한글 각 1자) 중앙값과 기본·1.5배 권장 범위를 계산한다.
    static func lengthGuidance(from commentSamples: [String]) -> LengthGuidance {
        let lengths = commentSamples
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map(\.count)
            .sorted()

        let median: Int
        if lengths.isEmpty {
            median = defaultMedianLength
        } else {
            let mid = lengths.count / 2
            if lengths.count % 2 == 1 {
                median = lengths[mid]
            } else {
                median = (lengths[mid - 1] + lengths[mid]) / 2
            }
        }

        let tolerance = max(3, Int((Double(median) * 0.35).rounded()))
        let minLength = max(2, median - tolerance)
        let maxLength = median + tolerance

        let extendedMedian = max(median + 2, Int((Double(median) * 1.5).rounded()))
        let extendedTolerance = max(4, Int((Double(extendedMedian) * 0.35).rounded()))
        let extendedMinLength = max(minLength + 2, extendedMedian - extendedTolerance)
        let extendedMaxLength = extendedMedian + extendedTolerance

        return LengthGuidance(
            median: median,
            minLength: minLength,
            maxLength: maxLength,
            targetWordCountDescription: wordCountDescription(for: median),
            extendedMedian: extendedMedian,
            extendedMinLength: extendedMinLength,
            extendedMaxLength: extendedMaxLength,
            extendedTargetWordCountDescription: wordCountDescription(for: extendedMedian)
        )
    }

    /// 생성된 댓글들이 목표 글자 수 범위를 벗어나 재시도가 필요한지 확인한다.
    static func needsLengthRetry(suggestions: [String], guidance: LengthGuidance?) -> Bool {
        guard let guidance else { return false }
        guard suggestions.count >= maxSuggestions else { return true }

        let baseMatches = suggestions.prefix(2).allSatisfy {
            $0.count >= guidance.minLength && $0.count <= guidance.maxLength
        }
        let extendedMatches = suggestions.dropFirst(2).prefix(2).allSatisfy {
            $0.count >= guidance.extendedMinLength && $0.count <= guidance.extendedMaxLength
        }
        return !(baseMatches && extendedMatches)
    }

    /// 추천 댓글 생성용 사용자 자료 프롬프트를 반환한다.
    ///
    /// - Parameters:
    ///   - context: 게시글 본문과 기존 댓글 텍스트.
    ///   - previous: 이미 추천된 댓글로, 피해야 하는 목록.
    ///   - commentSamples: 실제 화면에 표시된 다른 사람 댓글 표본.
    ///   - lengthRetry: 길이 보완을 위한 1회 재시도 여부.
    /// - Returns: 모델에 전달할 사용자 자료 문자열.
    static func make(
        context: String,
        previous: [String],
        commentSamples: [String] = [],
        lengthRetry: Bool = false,
        politenessRetry: Bool = false
    ) -> String {
        let previousBlock: String
        if previous.isEmpty {
            previousBlock = "없음"
        } else {
            previousBlock = previous
                .map { "- \($0)" }
                .joined(separator: "\n")
        }

        var sections: [String] = []

        let guidance = lengthGuidance(from: commentSamples)
        let retryNote = lengthRetry
            ? "\n이전 응답의 길이가 목표와 달랐습니다. 이번에는 앞 두 개는 \(guidance.minLength)~\(guidance.maxLength)자(공백 포함), 뒤 두 개는 \(guidance.extendedMinLength)~\(guidance.extendedMaxLength)자(공백 포함) 안팎으로 자연스럽게 맞춰 주세요."
            : ""
        sections.append("""
        [목표 길이]
        앞 두 개(1·2번): \(guidance.targetWordCountDescription) / 약 \(guidance.median)자 (허용 범위: \(guidance.minLength)~\(guidance.maxLength)자, 공백 포함)
        뒤 두 개(3·4번, 약 1.5배): \(guidance.extendedTargetWordCountDescription) / 약 \(guidance.extendedMedian)자 (허용 범위: \(guidance.extendedMinLength)~\(guidance.extendedMaxLength)자, 공백 포함)
        표본 댓글의 분위기와 글자 수 느낌을 참고하되 원문을 복사하지 말고, 한국어는 반드시 정중한 존댓말(해요체/합니다체)과 글쓴이에게 건네는 독자 시점으로 작성하세요.\(retryNote)
        """)

        if politenessRetry {
            sections.append("""
            [존댓말 보완]
            이전 응답에 반말·명령조·혼합 문장이 포함되어 제외되었습니다. 한국어 추천 댓글은 반드시 정중하고 부드러운 자연스러운 해요체 또는 합니다체 존댓말로 끝내세요.
            """)
        }

        sections.append("""
        [이전 추천]
        \(previousBlock)
        """)

        sections.append("""
        [게시글과 기존 댓글]
        \(context)
        """)

        return sections.joined(separator: "\n\n")
    }

    // MARK: - 정규화

    /// 생성된 추천 댓글 목록을 정규화하고 중복, 빈 항목, 제외 목록을 제거한다.
    static func finalize(_ values: [String], excluding: [String] = []) -> [String] {
        var result: [String] = []
        var seen = Set(excluding.map { normalize($0).lowercased() }.filter { !$0.isEmpty })

        for value in values {
            let cleaned = normalize(value)
            guard !cleaned.isEmpty, isAcceptableTone(cleaned) else { continue }

            let key = cleaned.lowercased()
            guard !seen.contains(key) else { continue }

            seen.insert(key)
            result.append(cleaned)
        }

        return result
    }

    /// 후보 목록에서 제외 대상을 거른 뒤 기본 길이 2개, 1.5배 길이 2개에 가장 가까운 서로 다른 최대 4개를 우선 선택한다.
    static func selectBest(
        _ values: [String],
        excluding: [String] = [],
        guidance: LengthGuidance?
    ) -> [String] {
        let unique = finalize(values, excluding: excluding)
        guard let guidance else {
            return Array(unique.prefix(maxSuggestions))
        }

        var remaining = Array(unique.enumerated())

        func pickBest(count: Int, target: Int, minLength: Int, maxLength: Int) -> [String] {
            var picked: [String] = []
            for _ in 0..<count where !remaining.isEmpty {
                let bestIndex = remaining.indices.min { lhsIdx, rhsIdx in
                    let lhs = remaining[lhsIdx]
                    let rhs = remaining[rhsIdx]
                    let lhsInRange = lhs.element.count >= minLength && lhs.element.count <= maxLength
                    let rhsInRange = rhs.element.count >= minLength && rhs.element.count <= maxLength
                    if lhsInRange != rhsInRange {
                        return lhsInRange
                    }
                    let lhsDistance = abs(lhs.element.count - target)
                    let rhsDistance = abs(rhs.element.count - target)
                    if lhsDistance != rhsDistance {
                        return lhsDistance < rhsDistance
                    }
                    return lhs.offset < rhs.offset
                }
                if let bestIndex {
                    picked.append(remaining.remove(at: bestIndex).element)
                }
            }
            return picked
        }

        let baseSelected = pickBest(
            count: 2,
            target: guidance.median,
            minLength: guidance.minLength,
            maxLength: guidance.maxLength
        )

        let extendedTarget: Int
        let extendedMinLength: Int
        let extendedMaxLength: Int
        if !baseSelected.isEmpty {
            let actualBaseAverage = Double(baseSelected.map(\.count).reduce(0, +)) / Double(baseSelected.count)
            if Int(actualBaseAverage.rounded()) != guidance.median {
                extendedTarget = max(Int(actualBaseAverage.rounded()) + 2, Int((actualBaseAverage * 1.5).rounded()))
                let extendedTolerance = max(4, Int((Double(extendedTarget) * 0.35).rounded()))
                extendedMinLength = max(guidance.minLength + 2, extendedTarget - extendedTolerance)
                extendedMaxLength = extendedTarget + extendedTolerance
            } else {
                extendedTarget = guidance.extendedMedian
                extendedMinLength = guidance.extendedMinLength
                extendedMaxLength = guidance.extendedMaxLength
            }
        } else {
            extendedTarget = guidance.extendedMedian
            extendedMinLength = guidance.extendedMinLength
            extendedMaxLength = guidance.extendedMaxLength
        }

        let extendedSelected = pickBest(
            count: 2,
            target: extendedTarget,
            minLength: extendedMinLength,
            maxLength: extendedMaxLength
        )
        return baseSelected + extendedSelected
    }

    private static func normalize(_ raw: String) -> String {
        var value = stripWrappingQuotes(raw)
        value = stripLeadingLabel(value)
        value = value.replacingOccurrences(of: "\r", with: " ")
        value = value.replacingOccurrences(of: "\n", with: " ")
        value = value.replacingOccurrences(of: "\t", with: " ")
        while value.contains("  ") {
            value = value.replacingOccurrences(of: "  ", with: " ")
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isAcceptableTone(_ text: String) -> Bool {
        guard containsHangul(text) else { return true }

        let segments = text
            .components(separatedBy: CharacterSet(charactersIn: ".!?\n"))
            .map { stripTrailingDecorations($0) }
            .filter { !$0.isEmpty }

        let hangulSegments = segments.filter { containsHangul($0) }
        guard !hangulSegments.isEmpty else { return false }

        return hangulSegments.allSatisfy { isPoliteKoreanEnding($0) }
    }

    private static func containsHangul(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0xAC00...0xD7A3).contains(scalar.value)
                || (0x3131...0x318E).contains(scalar.value)
                || (0x1100...0x11FF).contains(scalar.value)
        }
    }

    private static func stripTrailingDecorations(_ text: String) -> String {
        var scalars = Array(text.unicodeScalars)
        let trailingChars = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ".!?~…,\"'”’)］}」』ㅋㅎㅠㅜ·-—"))

        while let last = scalars.last {
            if trailingChars.contains(last) || (last.value > 0x2300 && (last.properties.isEmojiPresentation || last.properties.isEmoji)) {
                scalars.removeLast()
            } else {
                break
            }
        }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func isPoliteKoreanEnding(_ segment: String) -> Bool {
        if segment.hasSuffix("요") || segment.hasSuffix("니다") || segment.hasSuffix("십시오") {
            return true
        }
        if segment.hasSuffix("니까"), segment.count >= 3 {
            let prefix = segment.dropLast(2)
            if let lastScalar = prefix.unicodeScalars.last,
               (0xAC00...0xD7A3).contains(lastScalar.value),
               (lastScalar.value - 0xAC00) % 28 == 17 {
                return true
            }
        }
        return false
    }

    private static func stripLeadingLabel(_ value: String) -> String {
        value.replacingOccurrences(
            of: #"^댓글\s*\d+\s*[:.\-)]\s*"#,
            with: "",
            options: .regularExpression
        )
    }

    private static func stripWrappingQuotes(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let pairs: [(open: String, close: String)] = [
            ("\"", "\""),
            ("'", "'"),
            ("“", "”"),
            ("「", "」"),
            ("『", "』")
        ]

        for pair in pairs where result.count >= pair.open.count + pair.close.count {
            if result.hasPrefix(pair.open), result.hasSuffix(pair.close) {
                result = String(result.dropFirst(pair.open.count).dropLast(pair.close.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return result
    }
}
