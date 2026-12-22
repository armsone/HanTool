import Foundation

// Scope guard shared by every executor: public, unprotected media only.
//  * known subscription DRM services are refused before any request is made
//  * encrypted/DRM-marked manifests are refused as `protected` (no key is fetched, nothing is decrypted)
//  * encrypted MP4 boxes in a downloaded file are refused as `protected`
// This never weakens the app's own blocking: it only ever adds refusals.

enum TXSafety {
    /// Subscription DRM services (encrypted, licence-bound content). No ordinary public site is excluded by its name:
    /// whether content is protected is decided below from what is actually fetched (manifest keys, ContentProtection,
    /// encrypted MP4 boxes), which stays unchanged.
    private static let protectedHostSuffixes: [String] = [
        "netflix.com", "nflxvideo.net", "primevideo.com", "disneyplus.com", "hulu.com", "max.com", "hbomax.com",
        "peacocktv.com", "paramountplus.com", "tving.com", "wavve.com", "watcha.com", "coupangplay.com",
        "laftel.net", "tv.apple.com", "crunchyroll.com", "viki.com", "iq.com", "hotstar.com", "jiocinema.com",
        "sonyliv.com", "zee5.com", "spotify.com", "music.apple.com",
    ]

    static func protectedTargetName(host: String) -> String? {
        let h = host.lowercased()
        for s in protectedHostSuffixes where h == s || h.hasSuffix("." + s) { return s }
        return nil
    }

    static func isPrivateHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") || h.hasSuffix(".localhost") { return true }
        if h == "::1" || h.hasPrefix("fe80:") || h.hasPrefix("fc") || h.hasPrefix("fd") { return h.contains(":") }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        if parts[0] == 10 || parts[0] == 127 || parts[0] == 0 { return true }
        if parts[0] == 169 && parts[1] == 254 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        return false
    }

    /// The address the user gave: http/https only, a host, no embedded credentials, not a known protected target.
    static func validateInput(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 4096, let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else {
            throw TXFailure.unsupported("http 또는 https 영상 주소가 아닙니다.")
        }
        guard url.user == nil, url.password == nil else {
            throw TXFailure.auth("주소에 계정 정보가 들어 있어 사용하지 않습니다.")
        }
        if let name = protectedTargetName(host: host) {
            throw TXFailure.protected("보호된 서비스(\(name))의 영상은 이 방식으로 받지 않습니다.")
        }
        return url
    }

    // MARK: Streaming manifests

    /// HLS: any key line that is not METHOD=NONE, SAMPLE-AES, or DRM key formats mark an encrypted stream.
    /// Returns a reason when the playlist is protected. Nothing is fetched or decoded.
    static func hlsProtection(_ playlist: String) -> String? {
        for rawLine in playlist.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let up = line.uppercased()
            if up.hasPrefix("#EXT-X-KEY") || up.hasPrefix("#EXT-X-SESSION-KEY") {
                if up.contains("METHOD=NONE") && !up.contains("KEYFORMAT") { continue }
                return "암호화된 스트림(HLS 키)이라 받지 않습니다."
            }
            if up.hasPrefix("#EXT-X-FAXS-CM") || up.contains("SKD://") || up.contains("WIDEVINE")
                || up.contains("PLAYREADY") || up.contains("FAIRPLAY") {
                return "DRM으로 보호된 스트림이라 받지 않습니다."
            }
        }
        return nil
    }

    /// DASH: any ContentProtection element marks protected content.
    static func dashProtection(_ mpd: String) -> String? {
        let low = mpd.lowercased()
        if low.contains("<contentprotection") || low.contains(":contentprotection") {
            return "DRM으로 보호된 스트림(DASH)이라 받지 않습니다."
        }
        return nil
    }

    /// Encrypted MP4 (CENC): walks the box structure of the file (top-level hops by size, `moov`/`moof` fully parsed)
    /// and reports a protection-system header (`pssh`), encrypted sample entries (`encv`/`enca`) or a `sinf` scheme box.
    /// Reads only structure; nothing is decoded.
    static func mp4ProtectionReason(path: String) -> String? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        var offset: UInt64 = 0
        var hops = 0
        while offset + 8 <= size && hops < 4096 {
            hops += 1
            guard (try? h.seek(toOffset: offset)) != nil, let head = try? h.read(upToCount: 16), head.count >= 8 else { return nil }
            var boxSize = UInt64(head[0]) << 24 | UInt64(head[1]) << 16 | UInt64(head[2]) << 8 | UInt64(head[3])
            let type = String(bytes: head[4..<8], encoding: .ascii) ?? ""
            var headerLen: UInt64 = 8
            if boxSize == 1, head.count >= 16 {
                boxSize = 0
                for i in 8..<16 { boxSize = boxSize << 8 | UInt64(head[i]) }
                headerLen = 16
            } else if boxSize == 0 { boxSize = size - offset }
            guard boxSize >= headerLen, offset + boxSize <= size else { return nil }
            if ["moov", "moof"].contains(type), boxSize <= 64 * 1024 * 1024,
               (try? h.seek(toOffset: offset + headerLen)) != nil,
               let body = try? h.read(upToCount: Int(boxSize - headerLen)) {
                if mp4BoxesContainProtection(body, depth: 0) { return "암호화된 MP4(보호된 스트림)라 받지 않습니다." }
            }
            offset += boxSize
        }
        return nil
    }

    private static let mp4Containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl", "sinf", "schi", "mvex", "moof", "traf", "edts", "dinf"]

    private static func mp4BoxesContainProtection(_ data: Data, depth: Int) -> Bool {
        if depth > 8 { return false }
        var i = data.startIndex
        while i + 8 <= data.endIndex {
            let size = Int(data[i]) << 24 | Int(data[i + 1]) << 16 | Int(data[i + 2]) << 8 | Int(data[i + 3])
            let type = String(bytes: data[(i + 4)..<(i + 8)], encoding: .ascii) ?? ""
            guard size >= 8, i + size <= data.endIndex else { return false }
            if ["pssh", "sinf", "encv", "enca", "encs", "enct"].contains(type) { return true }
            let body = data[(i + 8)..<(i + size)]
            if mp4Containers.contains(type) {
                if mp4BoxesContainProtection(Data(body), depth: depth + 1) { return true }
            } else if type == "stsd", body.count > 8 {
                // 4 bytes version/flags + 4 bytes entry count, then sample entries (each a box).
                if stsdEntriesContainProtection(Data(body.dropFirst(8)), depth: depth + 1) { return true }
            }
            i += size
        }
        return false
    }

    private static func stsdEntriesContainProtection(_ data: Data, depth: Int) -> Bool {
        var i = data.startIndex
        while i + 8 <= data.endIndex {
            let size = Int(data[i]) << 24 | Int(data[i + 1]) << 16 | Int(data[i + 2]) << 8 | Int(data[i + 3])
            let type = String(bytes: data[(i + 4)..<(i + 8)], encoding: .ascii) ?? ""
            guard size >= 8, i + size <= data.endIndex else { return false }
            if ["encv", "enca", "encs", "enct"].contains(type) { return true }
            i += size
        }
        return false
    }

    static func looksLikeMediaPath(_ url: URL) -> Bool {
        ["mp4", "m4v", "mov", "webm", "mkv", "m4a", "mp3", "aac", "ogg", "oga", "ogv", "wav", "flac", "ts", "m2ts", "mpg", "mpeg", "avi"]
            .contains(url.pathExtension.lowercased())
    }

    static func isHLSPath(_ url: URL) -> Bool { url.pathExtension.lowercased() == "m3u8" }
    static func isDASHPath(_ url: URL) -> Bool { url.pathExtension.lowercased() == "mpd" }
}
