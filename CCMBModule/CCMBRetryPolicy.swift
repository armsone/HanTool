import Foundation

/// Retry timing and user-facing status text for consecutive CCMB failures.
internal enum CCMBRetryPolicy {

    // MARK: - Configuration

    /// Delay after failures 1 through 7. Later failures repeat the final value.
    private static let backoffSchedule: [TimeInterval] = [5, 15, 30, 60, 180, 300, 600]

    /// Delay used once the initial backoff schedule has been exhausted.
    private static let repeatDelay: TimeInterval = 600

    /// At this many seconds after the first failure, status reporting changes.
    private static let retryStatusBoundary: TimeInterval = 180

    /// At this many seconds after the first failure, recovery status begins.
    private static let recoveryStatusBoundary: TimeInterval = 600

    // MARK: - Delay

    /// Returns how long to wait before the next retry.
    ///
    /// `count` is one-based: the first failure passes `1`. `elapsed` is the
    /// amount of time since the first failure in the current consecutive
    /// failure sequence. If the normal backoff would cross a status boundary,
    /// the returned delay is shortened so that the retry lands exactly on that
    /// boundary and the status can be updated.
    ///
    /// Invalid counts produce no retry delay. Negative elapsed values are
    /// treated as zero; non-finite values are handled without trapping.
    static func delay(afterFailures count: Int, elapsed: TimeInterval) -> TimeInterval {
        guard count > 0 else { return 0 }

        let baseDelay: TimeInterval
        if count <= backoffSchedule.count {
            baseDelay = backoffSchedule[count - 1]
        } else {
            baseDelay = repeatDelay
        }

        // A negative elapsed time is not meaningful. NaN is also normalized so
        // the comparison below remains well-defined. Positive infinity passes
        // through, which leaves the base delay unchanged because no boundary
        // can be crossed.
        let normalizedElapsed: TimeInterval
        if elapsed.isNaN || elapsed <= 0 {
            normalizedElapsed = 0
        } else {
            normalizedElapsed = elapsed
        }

        var delay = baseDelay

        if normalizedElapsed < retryStatusBoundary {
            let cappedDelay = max(0, retryStatusBoundary - normalizedElapsed)
            delay = min(delay, cappedDelay)
        }

        if normalizedElapsed < recoveryStatusBoundary {
            let cappedDelay = max(0, recoveryStatusBoundary - normalizedElapsed)
            delay = min(delay, cappedDelay)
        }

        return max(0, delay)
    }

    // MARK: - Status message

    /// Returns the status message for an elapsed time since the first failure.
    ///
    /// The result is `nil` before 180 seconds, a connection-retry message from
    /// 180 seconds up to (but not including) 600 seconds, and a delayed
    /// automatic-recovery message from 600 seconds onward.
    static func message(elapsed: TimeInterval) -> String? {
        guard elapsed.isFinite, elapsed >= 0 else { return nil }
        if elapsed >= recoveryStatusBoundary {
            return "연결 지연 · 자동 복구 중"
        }
        if elapsed >= retryStatusBoundary {
            return "연결 재시도 중"
        }
        return nil
    }
}
