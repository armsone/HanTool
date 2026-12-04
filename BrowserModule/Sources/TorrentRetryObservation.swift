import Foundation
import Darwin

/// Local, app-only record of the engine's passive retry observations. Every line is rebuilt from
/// fixed enumerations and bounded integers; the helper's text is never written, so no address,
/// identifier, path, title or job reference can reach the file.
enum TorrentRetryObservation {
    static let maxInputBytes = 4096
    private static let marker = Data("\"retry_observation\"".utf8)
    private static let maxInteger: Int64 = 1 << 53

    static func sanitize(_ line: Data) -> Data? {
        guard line.count <= maxInputBytes, line.range(of: marker) != nil,
              let raw = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              raw["type"] as? String == "retry_observation", integer(raw["v"]) == 1 else { return nil }
        var out: [String: Any] = ["v": 1]
        var valid = true

        func choice(_ source: [String: Any], _ key: String, _ allowed: Set<String>) -> String {
            if let value = source[key] as? String, allowed.contains(value) { return value }
            valid = false
            return ""
        }
        func number(_ source: [String: Any], _ key: String) -> Int64 {
            if let value = integer(source[key]) { return value }
            valid = false
            return 0
        }
        // The key must be present: an explicit null stays null, and nothing is read as zero.
        func optional(_ source: [String: Any], _ key: String) -> Any {
            if source[key] is NSNull { return NSNull() }
            return number(source, key)
        }

        let record = choice(raw, "record", ["retry", "session_end"])
        out["record"] = record
        if record == "session_end" {
            for key in ["retries", "retries_unrecorded", "reopened_retries"] { out[key] = number(raw, key) }
            out["final"] = choice(raw, "final", ["measured", "unavailable"])
            out["final_queued_payload_bytes"] = optional(raw, "final_queued_payload_bytes")
        } else if record == "retry" {
            out["path"] = choice(raw, "path", ["idle_connected", "empty_pool"])
            out["outcome"] = choice(raw, "outcome", ["reopened", "queued_only"])
            out["end"] = choice(raw, "end", ["window_complete", "session_ended", "superseded"])
            if raw["reference_status"] != nil {
                out["reference_status"] = choice(raw, "reference_status", ["distinct", "coincident", "local_hint_unavailable", "exit_unavailable"])
            }
            out["anchor"] = choice(raw, "anchor", ["handshake", "queued"])
            out["comparison"] = choice(raw, "comparison", ["available", "pre_short", "post_short", "cadence_mismatch"])
            out["queued_payload_scope"] = choice(raw, "queued_payload_scope", ["torrent_session_queue_to_report"])
            for key in ["queued", "reopened", "observed_ms"] { out[key] = number(raw, key) }
            for key in ["anchor_offset_ms", "pre_ms", "post_ms", "pre_useful_bytes", "post_useful_bytes",
                        "queued_payload_before", "queued_payload_after", "queued_payload_delta"] {
                out[key] = optional(raw, key)
            }
            guard let connections = raw["connections"] as? [[String: Any]], connections.count <= 3 else { return nil }
            out["connections"] = connections.map { c -> [String: Any] in
                var entry: [String: Any] = [
                    "source": choice(c, "source", ["unspecified_discovery", "other_discovery"]),
                    "peer_id": choice(c, "peer_id", ["same", "changed", "previous_unknown"]),
                    "first_block": choice(c, "first_block", ["received", "not_within_window", "closed_before_block",
                                                             "session_ended_before_block", "superseded_before_block"]),
                    "first_block_ms": optional(c, "first_block_ms"),
                    "yourip": choice(c, "yourip", ["selected_exit", "local_route_hint", "unspecified", "other",
                                                   "missing", "not_received"]),
                ]
                for key in ["handshake_ms", "useful_bytes", "watched_ms"] { entry[key] = number(c, key) }
                if entry["yourip"] as? String == "selected_exit", let country = c["country"] as? String,
                   country.utf8.count == 2, country.utf8.allSatisfy({ $0 >= 65 && $0 <= 90 }) {
                    entry["country"] = country
                }
                return entry
            }
        }
        guard valid, var data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return nil }
        data.append(0x0A)
        return data
    }

    private static func integer(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let result = n.int64Value
        guard result >= 0, result <= maxInteger, NSNumber(value: result) == n else { return nil }
        return result
    }
}

/// Two known files in one owner-only directory; writes happen on a private serial queue.
final class TorrentRetryObservationStore: @unchecked Sendable {
    static let shared: TorrentRetryObservationStore? = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        .map { TorrentRetryObservationStore(directory: $0
            .appendingPathComponent("HanTool", isDirectory: true)
            .appendingPathComponent("TorrentRetryDiagnostics", isDirectory: true)) }

    static let currentName = "retry-current.jsonl"
    static let previousName = "retry-previous.jsonl"

    private let directory: URL
    private let maxFileBytes: Int
    private let queue = DispatchQueue(label: "htd.torrent.retry-observation", qos: .utility)

    init(directory: URL, maxFileBytes: Int = 64 * 1024) {
        self.directory = directory
        self.maxFileBytes = maxFileBytes
    }

    func record(_ helperLine: Data) {
        guard let line = TorrentRetryObservation.sanitize(helperLine) else { return }
        queue.async { self.append(line) }
    }

    /// Bounded wait for queued writes, used only while the app is quitting.
    func flush(timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    // A failed write drops the observation; it never affects the download.
    private func append(_ line: Data) {
        try? FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        let dir = directory.path
        if mkdir(dir, 0o700) != 0 && errno != EEXIST { return }
        var st = stat()
        guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == geteuid(),
              chmod(dir, 0o700) == 0 else { return }
        let current = directory.appendingPathComponent(Self.currentName).path
        if lstat(current, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, Int(st.st_size) + line.count > maxFileBytes {
            guard rename(current, directory.appendingPathComponent(Self.previousName).path) == 0 else { return }
        }
        let fd = open(current, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == geteuid(), st.st_nlink == 1,
              fchmod(fd, 0o600) == 0, Int(st.st_size) + line.count <= maxFileBytes else { return }
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
}
