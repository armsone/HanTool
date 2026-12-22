import Foundation
import Darwin

/// Local check of a file WebKit saved for a direct page download: `htd-tech-hantool --inspect-file … --full-check`
/// (document sniff, protection marks, complete decode of every track, tail and length checks). It only reads the
/// finished file in our own work folder; it downloads nothing and talks to no server.
/// What the open page says about the video it shows (never an address or a site name).
struct DirectFileExpectation: Equatable {
    /// Whole-video length (seconds) from the page's standard metadata (og/schema.org), nil = none.
    var expectedDuration: Double?
}

enum DirectFileCheck {
    /// `expectation` is the length the open page announces for this video through standard metadata (nil = none): a file
    /// clearly shorter than that is not the whole video (`--expect-duration`). Every direct file also gets the content
    /// check for a picture-and-sound freeze that lasts to the end (`--tail-check`); neither looks at an address or a site.
    static func arguments(path: String, workDirectory: String, jobId: String, generation: Int, toolsDir: String?,
                          expectation: DirectFileExpectation? = nil) -> [String] {
        var a = ["--inspect-file", path, "--out-dir", workDirectory, "--full-check", "--tail-check", "--job-id", jobId, "--generation", "\(generation)"]
        if let toolsDir { a += ["--tools-dir", toolsDir] }
        if let d = expectation?.expectedDuration, d > 0, d < 1_000_000 { a += ["--expect-duration", String(format: "%.3f", d)] }
        return a
    }

    /// The verdict from the executor's single `inspected` event. Anything short of a clean, complete answer that
    /// really included the full check is "unavailable" (never an accidental pass).
    static func verdict(event payload: [String: Any]?, cleanExit: Bool, cancelled: Bool) -> DirectFileVerdict {
        if cancelled { return .cancelled }
        guard cleanExit, let payload, let verdict = payload["verdict"] as? String else {
            return .unavailable("검사 프로그램이 끝까지 실행되지 않았습니다.")
        }
        let findings = (payload["findings"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
        let text = String(findings.prefix(2).joined(separator: " ").prefix(240))
        switch verdict {
        case "ok":
            let checks = payload["checks"] as? [String] ?? []
            return checks.contains("full_check") ? .ok : .unavailable("전체 검사 단계가 실행되지 않았습니다.")
        case "defect":
            return .defect(text.isEmpty ? "검사에서 문제가 확인되었습니다." : text)
        default:
            return .unavailable(text.isEmpty ? "검사 도구를 쓸 수 없거나 시간이 부족했습니다." : text)
        }
    }
}
