import Foundation
import CryptoKit

public struct ValidatedMagnetURI: Equatable {
    public let infoHashHex: String
    public let v1InfoHashHex: String?
    public let v2InfoHashHex: String?
    public let canonicalURI: String
    public let displayName: String?
    public let trackers: [String]

    public var isV2Only: Bool { v1InfoHashHex == nil && v2InfoHashHex != nil }
    public var isHybrid: Bool { v1InfoHashHex != nil && v2InfoHashHex != nil }

    public init(
        infoHashHex: String,
        v1InfoHashHex: String? = nil,
        v2InfoHashHex: String? = nil,
        canonicalURI: String,
        displayName: String?,
        trackers: [String]
    ) {
        self.infoHashHex = infoHashHex
        self.v1InfoHashHex = v1InfoHashHex ?? (infoHashHex.count == 40 ? infoHashHex : nil)
        self.v2InfoHashHex = v2InfoHashHex ?? (infoHashHex.count == 64 ? infoHashHex : nil)
        self.canonicalURI = canonicalURI
        self.displayName = displayName
        self.trackers = trackers
    }
}

public struct TorrentMetadataSummary: Equatable {
    public let v1InfoHashHex: String?
    public let v2InfoHashHex: String?
    public let isV1: Bool
    public let isV2: Bool
    public var isHybrid: Bool { isV1 && isV2 }
}

public struct TorrentMagnetError: LocalizedError, Equatable {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) {
        self.message = message
    }
}

public enum TorrentMagnet {
    public static let maxRawMagnetLength = 16 * 1024
    public static let maxMagnetLength = 8192
    public static let maxQueryParameters = 128
    public static let maxTrackers = 64
    public static let maxTrackerURLLength = 2048
    public static let maxDisplayNameLength = 120
    private static let maxBencodeDepth = 64

    private static let invisibleScalars: Set<UInt32> = [
        0xFEFF, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F,
        0x2060, 0x00AD,
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x2066, 0x2067, 0x2068, 0x2069
    ]
    private static let wrapperPairs: [(Character, Character)] = [
        ("\"", "\""), ("'", "'"), ("`", "`"),
        ("\u{201C}", "\u{201D}"), ("\u{2018}", "\u{2019}"),
        ("\u{00AB}", "\u{00BB}"), ("\u{2039}", "\u{203A}"),
        ("<", ">")
    ]
    private static let leadingWrapperChars: Set<Character> = [
        "\"", "'", "`", "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}", "\u{00AB}", "\u{2039}", "<"
    ]

    private static func trimInvisibleAndWhitespace(_ raw: String) -> String {
        var scalars = Array(raw.unicodeScalars)
        while let first = scalars.first,
              CharacterSet.whitespacesAndNewlines.contains(first) || invisibleScalars.contains(first.value) {
            scalars.removeFirst()
        }
        while let last = scalars.last,
              CharacterSet.whitespacesAndNewlines.contains(last) || invisibleScalars.contains(last.value) {
            scalars.removeLast()
        }
        return String(String.UnicodeScalarView(scalars))
    }

    public static func normalizeMagnetCandidate(_ raw: String) -> String {
        var current = trimInvisibleAndWhitespace(raw)
        var changed = true
        while changed {
            changed = false
            for (open, close) in wrapperPairs {
                if current.count >= 2, current.first == open, current.last == close {
                    current = trimInvisibleAndWhitespace(String(current.dropFirst().dropLast()))
                    changed = true
                    break
                }
            }
        }
        return current
    }

    /// Returns true if normalized input begins with `magnet:` (case-insensitive) and should be intercepted before URL/search flows.
    public static func looksLikeMagnetInput(_ raw: String) -> Bool {
        var s = trimInvisibleAndWhitespace(raw)
        while let first = s.first, leadingWrapperChars.contains(first) {
            s = trimInvisibleAndWhitespace(String(s.dropFirst()))
        }
        var prefix = ""
        for scalar in s.unicodeScalars {
            if invisibleScalars.contains(scalar.value) { continue }
            prefix.unicodeScalars.append(scalar)
            if prefix.count >= 7 { break }
        }
        return prefix.lowercased() == "magnet:"
    }

    /// Strictly validates and normalizes v1 (`btih`), v2 (`btmh:1220...`), and hybrid BitTorrent magnet URIs.
    /// Rejects non-magnet schemes, fragments, control chars, encoded keys, unsupported multihash tags/lengths,
    /// invalid `xt` percent-encoding (decoded exactly once, ASCII alphanumerics and ':' only), conflicting infohashes, and ignores/strips `ws`/`as`/`xs`/`x.pe` and unknown parameters.
    public static func parse(_ raw: String) -> Result<ValidatedMagnetURI, TorrentMagnetError> {
        guard raw.utf8.count <= maxRawMagnetLength else {
            return .failure(TorrentMagnetError("마그넷 주소가 너무 깁니다 (입력 최대 16KB)."))
        }
        let trimmed = normalizeMagnetCandidate(raw)
        guard !trimmed.isEmpty else {
            return .failure(TorrentMagnetError("마그넷 주소가 비어 있습니다."))
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return .failure(TorrentMagnetError("마그넷 주소에 허용되지 않는 제어 문자가 있습니다."))
            }
        }
        guard trimmed.prefix(7).lowercased() == "magnet:" else {
            return .failure(TorrentMagnetError("지원하지 않는 주소 형식입니다. magnet:?xt=urn:btih:... 또는 magnet:?xt=urn:btmh:1220... 형식을 사용하세요."))
        }
        let afterScheme = trimmed.dropFirst(7)
        guard afterScheme.first == "?" else {
            return .failure(TorrentMagnetError("올바른 마그넷 형식이 아닙니다. magnet:?xt=... 형식을 사용하세요."))
        }
        guard !afterScheme.contains("#") else {
            return .failure(TorrentMagnetError("마그넷 주소에 '#' 조각을 포함할 수 없습니다."))
        }

        let query = String(afterScheme.dropFirst())
        guard !query.isEmpty else {
            return .failure(TorrentMagnetError("마그넷 주소에 xt=urn:btih:... 또는 xt=urn:btmh:1220... 정보 해시가 필요합니다."))
        }
        guard !query.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return .failure(TorrentMagnetError("마그넷 주소 안에 공백을 포함할 수 없습니다."))
        }

        let segments = query.split(separator: "&", omittingEmptySubsequences: false)
        guard segments.count <= maxQueryParameters else {
            return .failure(TorrentMagnetError("마그넷 주소의 매개변수가 너무 많습니다."))
        }

        var normalizedV1Hex: String?
        var normalizedV2Hex: String?
        var displayName: String?
        var trackers: [String] = []
        var seenTrackers = Set<String>()

        for seg in segments {
            guard !seg.isEmpty, let eqIdx = seg.firstIndex(of: "=") else {
                return .failure(TorrentMagnetError("마그넷 주소 형식이 올바르지 않습니다. magnet:?xt=... 형식을 확인하세요."))
            }
            let rawKey = String(seg[..<eqIdx])
            let rawVal = String(seg[seg.index(after: eqIdx)...])

            // Reject percent-encoded or non-ASCII query parameter names to block smuggling tricks.
            guard isSafeASCIIParamKey(rawKey) else {
                return .failure(TorrentMagnetError("마그넷 주소에 올바르지 않은 매개변수 이름이 있습니다."))
            }
            let key = rawKey.lowercased()

            if isNumberedKey(key, base: "xt") {
                guard let xtValue = decodeXTValue(rawVal) else {
                    return .failure(TorrentMagnetError("마그넷 정보 해시(xt)의 인코딩이 올바르지 않습니다."))
                }
                let lowerVal = xtValue.lowercased()
                if lowerVal.hasPrefix("urn:btih:") {
                    let hashToken = String(xtValue.dropFirst(9))
                    guard let hex40 = normalizeBTIH(hashToken) else {
                        return .failure(TorrentMagnetError("btih 해시는 40자리 16진수(HEX) 또는 32자리 Base32여야 합니다."))
                    }
                    if let existing = normalizedV1Hex, existing != hex40 {
                        return .failure(TorrentMagnetError("서로 다른 여러 btih(v1) infohash가 포함된 마그넷 주소는 지원하지 않습니다."))
                    }
                    normalizedV1Hex = hex40
                } else if lowerVal.hasPrefix("urn:btmh:") {
                    let hashToken = String(xtValue.dropFirst(9))
                    guard let hex64 = normalizeBTMH(hashToken) else {
                        return .failure(TorrentMagnetError("btmh 해시는 1220 접두사와 64자리 16진수 SHA-256(총 68자)이어야 합니다."))
                    }
                    if let existing = normalizedV2Hex, existing != hex64 {
                        return .failure(TorrentMagnetError("서로 다른 여러 btmh(v2) infohash가 포함된 마그넷 주소는 지원하지 않습니다."))
                    }
                    normalizedV2Hex = hex64
                } else {
                    return .failure(TorrentMagnetError("지원하지 않는 마그넷 URN입니다. urn:btih: 또는 urn:btmh:1220... 형식만 지원합니다."))
                }
            } else if key == "dn" {
                if displayName == nil, let decoded = decodeQueryValue(rawVal) {
                    displayName = sanitizeDisplayName(decoded)
                }
            } else if isNumberedKey(key, base: "tr") {
                guard let decoded = decodeQueryValue(rawVal),
                      let validTracker = validateTrackerURL(decoded) else {
                    continue
                }
                if trackers.count < maxTrackers, seenTrackers.insert(validTracker).inserted {
                    trackers.append(validTracker)
                }
            }
            // Note: ws / as / xs / x.pe and other extra query parameters are intentionally ignored and never forwarded.
        }

        guard normalizedV1Hex != nil || normalizedV2Hex != nil else {
            return .failure(TorrentMagnetError("마그넷 주소에 xt=urn:btih:... 또는 xt=urn:btmh:1220... 정보 해시가 필요합니다."))
        }

        var xtParts: [String] = []
        if let v1 = normalizedV1Hex {
            xtParts.append("xt=urn:btih:\(v1)")
        }
        if let v2 = normalizedV2Hex {
            xtParts.append("xt=urn:btmh:1220\(v2)")
        }
        var canonical = "magnet:?" + xtParts.joined(separator: "&")
        if let dn = displayName, !dn.isEmpty {
            canonical += "&dn=\(encodeQueryValue(dn))"
        }
        for tr in trackers {
            canonical += "&tr=\(encodeQueryValue(tr))"
        }
        guard canonical.utf8.count <= maxMagnetLength else {
            return .failure(TorrentMagnetError("정규화된 마그넷 주소가 허용 크기(8KB)를 초과합니다."))
        }

        let primaryHex = normalizedV1Hex ?? normalizedV2Hex!
        return .success(ValidatedMagnetURI(
            infoHashHex: primaryHex,
            v1InfoHashHex: normalizedV1Hex,
            v2InfoHashHex: normalizedV2Hex,
            canonicalURI: canonical,
            displayName: displayName,
            trackers: trackers
        ))
    }

    public static func defaultDisplayTitle(for validated: ValidatedMagnetURI) -> String {
        if let dn = validated.displayName, !dn.isEmpty {
            return dn
        }
        return "마그넷 (\(validated.infoHashHex.prefix(8))...)"
    }

    public static func sanitizeDisplayName(_ raw: String) -> String? {
        var cleaned = ""
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                cleaned.append(" ")
            } else if scalar == "/" || scalar == "\\" || scalar == ":" {
                cleaned.append(" ")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        let collapsed = cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        guard !collapsed.isEmpty, collapsed != ".", collapsed != ".." else {
            return nil
        }
        if collapsed.count > maxDisplayNameLength {
            return String(collapsed.prefix(maxDisplayNameLength))
        }
        return collapsed
    }

    /// Normalizes a 40-char hex or 32-char RFC4648 Base32 btih token into canonical 40-char lowercase hex.
    public static func normalizeBTIH(_ token: String) -> String? {
        let bytes = Array(token.utf8)
        if bytes.count == 40 {
            var out = ""
            out.reserveCapacity(40)
            for b in bytes {
                switch b {
                case 48...57: // '0'...'9'
                    out.append(Character(UnicodeScalar(b)))
                case 65...70: // 'A'...'F' -> lowercase
                    out.append(Character(UnicodeScalar(b + 32)))
                case 97...102: // 'a'...'f'
                    out.append(Character(UnicodeScalar(b)))
                default:
                    return nil
                }
            }
            return out
        }
        if bytes.count == 32 {
            guard let raw20 = decodeBase32(bytes), raw20.count == 20 else { return nil }
            return raw20.map { String(format: "%02x", $0) }.joined()
        }
        return nil
    }

    /// Normalizes a 68-char BEP 52 `btmh` token (`1220` + 64 hex SHA-256) into canonical 64-char lowercase hex.
    public static func normalizeBTMH(_ token: String) -> String? {
        let bytes = Array(token.utf8)
        guard bytes.count == 68 else { return nil }
        // Multihash tag 0x12 (sha2-256) + length 0x20 (32 bytes) -> ASCII "1220"
        guard bytes[0] == 49, bytes[1] == 50, bytes[2] == 50, bytes[3] == 48 else {
            return nil
        }
        return normalizeLowerHex(bytes[4...])
    }

    private static func normalizeLowerHex(_ bytes: ArraySlice<UInt8>) -> String? {
        var out = ""
        out.reserveCapacity(bytes.count)
        for b in bytes {
            switch b {
            case 48...57:
                out.append(Character(UnicodeScalar(b)))
            case 65...70:
                out.append(Character(UnicodeScalar(b + 32)))
            case 97...102:
                out.append(Character(UnicodeScalar(b)))
            default:
                return nil
            }
        }
        return out
    }

    /// Computes the v1 infohash (40 lowercase hex chars) only when the `.torrent` actually contains valid v1 metadata.
    /// Never computes SHA-1 for v2-only torrents.
    public static func v1InfoHashHex(fromTorrentData data: Data) -> String? {
        return inspectTorrentMetadata(fromTorrentData: data)?.v1InfoHashHex
    }

    /// Inspects and validates `.torrent` metadata (v1, v2-only, or hybrid) and returns its exact verified identities.
    public static func inspectTorrentMetadata(fromTorrentData data: Data) -> TorrentMetadataSummary? {
        guard !data.isEmpty, data.count <= 20 * 1024 * 1024 else { return nil }
        guard let topLevel = extractTopLevelSlices(from: data) else { return nil }
        return validateInfoAndPieceLayers(
            data: data,
            infoRange: topLevel.infoRange,
            pieceLayersRange: topLevel.pieceLayersRange
        )
    }

    // MARK: - Private Helpers

    private static func isSafeASCIIParamKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.count <= 32 else { return false }
        for b in key.utf8 {
            let ok = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 46 || b == 95 || b == 45
            if !ok { return false }
        }
        return true
    }

    private static func isNumberedKey(_ key: String, base: String) -> Bool {
        if key == base { return true }
        let prefix = base + "."
        guard key.hasPrefix(prefix) else { return false }
        let suffix = key.dropFirst(prefix.count)
        return !suffix.isEmpty && suffix.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    /// Percent-decodes an `xt` value exactly once. An encoded value may only yield ASCII alphanumerics and ':',
    /// so delimiters, controls, whitespace, path separators and a second layer of encoding ('%') are all rejected.
    /// Values without '%' are returned unchanged for the URN/hash validation that follows.
    private static func decodeXTValue(_ raw: String) -> String? {
        guard raw.utf8.contains(UInt8(ascii: "%")) else { return raw }
        func hexValue(_ b: UInt8) -> UInt8? {
            switch b {
            case 48...57: return b - 48
            case 65...70: return b - 55
            case 97...102: return b - 87
            default: return nil
            }
        }
        let bytes = Array(raw.utf8)
        var out = ""
        var i = 0
        while i < bytes.count {
            var byte = bytes[i]
            if byte == UInt8(ascii: "%") {
                guard i + 2 < bytes.count,
                      let high = hexValue(bytes[i + 1]),
                      let low = hexValue(bytes[i + 2]) else { return nil }
                byte = high << 4 | low
                i += 3
            } else {
                i += 1
            }
            switch byte {
            case 48...58, 65...90, 97...122: // '0'...'9' and ':', 'A'...'Z', 'a'...'z'
                out.unicodeScalars.append(UnicodeScalar(byte))
            default:
                return nil
            }
        }
        return out
    }

    private static func decodeBase32(_ bytes: [UInt8]) -> [UInt8]? {
        var buffer: UInt32 = 0
        var bitsLeft = 0
        var out: [UInt8] = []
        out.reserveCapacity(20)
        for b in bytes {
            let val: UInt32
            if b >= 65 && b <= 90 {
                val = UInt32(b - 65)
            } else if b >= 97 && b <= 122 {
                val = UInt32(b - 97)
            } else if b >= 50 && b <= 55 {
                val = UInt32(b - 50 + 26)
            } else {
                return nil
            }
            buffer = (buffer << 5) | val
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                out.append(UInt8((buffer >> bitsLeft) & 0xFF))
            }
        }
        guard bitsLeft == 0, out.count == 20 else { return nil }
        return out
    }

    private static func decodeQueryValue(_ raw: String) -> String? {
        let withSpaces = raw.replacingOccurrences(of: "+", with: " ")
        guard let decoded = withSpaces.removingPercentEncoding else { return nil }
        for scalar in decoded.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return nil
            }
        }
        return decoded
    }

    private static func encodeQueryValue(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private static func validateTrackerURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxTrackerURLLength else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https" || scheme == "udp"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Returns `(v1, v2)` verified infohashes only when the `.torrent` metadata and any piece layers pass validation.
    public static func torrentIdentities(fromTorrentData data: Data) -> (v1: String?, v2: String?)? {
        guard let summary = inspectTorrentMetadata(fromTorrentData: data) else { return nil }
        return (summary.v1InfoHashHex, summary.v2InfoHashHex)
    }

    // MARK: - Raw Bencode Info & BEP 52 Validation

    private static let maxMetadataFileCount = 100_000
    private static let maxPieceLengthBytes: Int64 = 512 * 1024 * 1024
    private static let minV2PieceLengthBytes: Int64 = 16_384
    private static let maxTorrentMetaSize: Int64 = 20 * 1024 * 1024

    private struct TopLevelSlices {
        let infoRange: Range<Data.Index>
        let pieceLayersRange: Range<Data.Index>?
    }

    private struct V1FileRecord {
        let path: [String]
        let length: Int64
        let isPadding: Bool
    }

    private struct V2FileRecord {
        let path: [String]
        let length: Int64
        let offset: Int64
    }

    private static func extractTopLevelSlices(from data: Data) -> TopLevelSlices? {
        var idx = data.startIndex
        guard idx < data.endIndex, data[idx] == 0x64 else { return nil } // 'd'
        idx = data.index(after: idx)
        var infoRange: Range<Data.Index>?
        var pieceLayersRange: Range<Data.Index>?
        var seenKeys = Set<Data>()
        var closed = false

        while idx < data.endIndex {
            if data[idx] == 0x65 { // 'e'
                idx = data.index(after: idx)
                closed = true
                break
            }
            guard let keySlice = readBencodeStringRange(data, idx: &idx) else { return nil }
            let keyData = data.subdata(in: keySlice)
            guard seenKeys.insert(keyData).inserted else { return nil }
            let valStart = idx
            guard skipBencodeValue(data, idx: &idx, depth: 0) else { return nil }
            let valEnd = idx
            if keyData == Data("info".utf8) {
                guard valStart < valEnd, data[valStart] == 0x64 else { return nil }
                infoRange = valStart..<valEnd
            } else if keyData == Data("piece layers".utf8) {
                guard valStart < valEnd, data[valStart] == 0x64 else { return nil }
                pieceLayersRange = valStart..<valEnd
            }
        }
        guard closed, idx == data.endIndex, let infoRange else { return nil }
        return TopLevelSlices(infoRange: infoRange, pieceLayersRange: pieceLayersRange)
    }

    private static func validateInfoAndPieceLayers(
        data: Data,
        infoRange: Range<Data.Index>,
        pieceLayersRange: Range<Data.Index>?
    ) -> TorrentMetadataSummary? {
        var idx = infoRange.lowerBound
        guard idx < infoRange.upperBound, data[idx] == 0x64 else { return nil }
        idx = data.index(after: idx)

        var seenKeys = Set<Data>()
        var pieceLength: Int64?
        var metaVersion: Int64?
        var hasPieces = false
        var piecesHashCount = 0
        var singleLength: Int64?
        var v1Files: [V1FileRecord]?
        var nameVal: String?
        var nameUtf8Val: String?
        var fileTreeRange: Range<Data.Index>?
        var closed = false

        while idx < infoRange.upperBound {
            if data[idx] == 0x65 {
                idx = data.index(after: idx)
                closed = true
                break
            }
            guard let keyRange = readBencodeStringRange(data, idx: &idx) else { return nil }
            let keyData = data.subdata(in: keyRange)
            guard seenKeys.insert(keyData).inserted else { return nil }

            switch String(data: keyData, encoding: .utf8) {
            case "piece length":
                guard let v = readBencodeInt64(data, idx: &idx),
                      v > 0, v <= maxPieceLengthBytes else { return nil }
                pieceLength = v

            case "meta version":
                guard let v = readBencodeInt64(data, idx: &idx) else { return nil }
                metaVersion = v

            case "pieces":
                guard let r = readBencodeStringRange(data, idx: &idx) else { return nil }
                let count = data.distance(from: r.lowerBound, to: r.upperBound)
                guard count > 0, count % 20 == 0 else { return nil }
                hasPieces = true
                piecesHashCount = count / 20

            case "length":
                guard let v = readBencodeInt64(data, idx: &idx), v > 0 else { return nil }
                singleLength = v

            case "name":
                guard let r = readBencodeStringRange(data, idx: &idx),
                      let parsed = validateCanonicalPathComponent(data.subdata(in: r), rejectOuterWhitespace: true) else {
                    return nil
                }
                nameVal = parsed

            case "name.utf-8":
                guard let r = readBencodeStringRange(data, idx: &idx),
                      let parsed = validateCanonicalPathComponent(data.subdata(in: r), rejectOuterWhitespace: true) else {
                    return nil
                }
                nameUtf8Val = parsed

            case "files":
                guard let parsedFiles = readV1FilesList(data, idx: &idx, depth: 1) else { return nil }
                v1Files = parsedFiles

            case "file tree":
                let valStart = idx
                guard valStart < infoRange.upperBound, data[valStart] == 0x64,
                      skipBencodeValue(data, idx: &idx, depth: 1) else { return nil }
                fileTreeRange = valStart..<idx

            default:
                guard skipBencodeValue(data, idx: &idx, depth: 1) else { return nil }
            }
        }

        guard closed, idx == infoRange.upperBound, let pieceLength else { return nil }
        if let mv = metaVersion, mv != 2 { return nil }

        let hasV2 = (metaVersion == 2 && fileTreeRange != nil)
        if (metaVersion == 2) != (fileTreeRange != nil) { return nil }

        let bestName = nameUtf8Val ?? nameVal
        let hasV1Single = (singleLength != nil && v1Files == nil)
        let hasV1Multi = (singleLength == nil && v1Files != nil && !v1Files!.isEmpty)
        let hasV1 = hasPieces && (hasV1Single || hasV1Multi)
        if hasPieces && !(hasV1Single || hasV1Multi) { return nil }
        if !hasPieces && (singleLength != nil || v1Files != nil) { return nil }
        if hasV1 && bestName == nil { return nil }
        guard hasV1 || hasV2 else { return nil }

        var v2Files: [V2FileRecord] = []
        var expectedLayers: [Data: Int64] = [:]

        if hasV2, let ftRange = fileTreeRange {
            guard pieceLength >= minV2PieceLengthBytes, (pieceLength & (pieceLength - 1)) == 0 else {
                return nil
            }
            var v2Offset: Int64 = 0
            var fileCount = 0
            var seenLowerFiles = Set<String>()
            var seenLowerDirs = Set<String>()
            guard validateV2FileTree(
                data,
                range: ftRange,
                pieceLength: pieceLength,
                depth: 0,
                pathPrefix: [],
                v2Offset: &v2Offset,
                fileCount: &fileCount,
                seenLowerFiles: &seenLowerFiles,
                seenLowerDirs: &seenLowerDirs,
                filesOut: &v2Files,
                expectedLayers: &expectedLayers
            ) else {
                return nil
            }
            var v2Total: Int64 = 0
            for f in v2Files {
                let (next, ov) = v2Total.addingReportingOverflow(f.length)
                if ov { return nil }
                v2Total = next
            }
            guard !v2Files.isEmpty, v2Total > 0 else { return nil }
            guard validatePieceLayersDict(
                data: data,
                range: pieceLayersRange,
                expectedLayers: expectedLayers
            ) else {
                return nil
            }
        }

        if hasV1 && hasV2 {
            var v1Total: Int64 = 0
            if let sLen = singleLength {
                v1Total = sLen
                guard v2Files.count == 1, v2Files[0].path.count == 1, v2Files[0].length == sLen, v2Files[0].path[0] == bestName else {
                    return nil
                }
            } else if let v1List = v1Files {
                var offset: Int64 = 0
                var v1NonPad: [(path: [String], length: Int64, offset: Int64)] = []
                for f in v1List {
                    let (next, ov) = v1Total.addingReportingOverflow(f.length)
                    if ov { return nil }
                    v1Total = next
                    if f.isPadding {
                        guard f.length > 0, f.length < pieceLength,
                              offset > 0, (offset % pieceLength) != 0,
                              ((offset + f.length) % pieceLength) == 0 else {
                            return nil
                        }
                        offset += f.length
                    } else {
                        v1NonPad.append((f.path, f.length, offset))
                        offset += f.length
                    }
                }
                guard v1NonPad.count == v2Files.count else { return nil }
                for i in 0..<v1NonPad.count {
                    guard v1NonPad[i].length == v2Files[i].length,
                          v1NonPad[i].offset == v2Files[i].offset,
                          v1NonPad[i].path == v2Files[i].path else {
                        return nil
                    }
                }
            }
            let (sumLen, ov) = v1Total.addingReportingOverflow(pieceLength - 1)
            if ov || v1Total <= 0 { return nil }
            if Int64(piecesHashCount) != (sumLen / pieceLength) {
                return nil
            }
        } else if hasV1, let v1List = v1Files {
            var v1Total: Int64 = 0
            var seenLower = Set<String>()
            for f in v1List {
                let (next, ov) = v1Total.addingReportingOverflow(f.length)
                if ov { return nil }
                v1Total = next
                let lower = f.path.joined(separator: "/").lowercased()
                guard seenLower.insert(lower).inserted else { return nil }
            }
            guard v1Total > 0 else { return nil }
        }

        let infoSlice = data.subdata(in: infoRange)
        let v1Hex: String? = hasV1 ? Insecure.SHA1.hash(data: infoSlice).map { String(format: "%02x", $0) }.joined() : nil
        let v2Hex: String? = hasV2 ? SHA256.hash(data: infoSlice).map { String(format: "%02x", $0) }.joined() : nil
        return TorrentMetadataSummary(
            v1InfoHashHex: v1Hex,
            v2InfoHashHex: v2Hex,
            isV1: hasV1,
            isV2: hasV2
        )
    }

    private static func readV1FilesList(_ data: Data, idx: inout Data.Index, depth: Int) -> [V1FileRecord]? {
        guard depth <= maxBencodeDepth, idx < data.endIndex, data[idx] == 0x6C else { return nil } // 'l'
        idx = data.index(after: idx)
        var records: [V1FileRecord] = []
        var closed = false

        while idx < data.endIndex {
            if data[idx] == 0x65 {
                idx = data.index(after: idx)
                closed = true
                break
            }
            guard records.count < maxMetadataFileCount, idx < data.endIndex, data[idx] == 0x64 else { return nil }
            idx = data.index(after: idx)

            var seenKeys = Set<Data>()
            var length: Int64?
            var pathParts: [String]?
            var utf8Parts: [String]?
            var attrStr: String?
            var dictClosed = false

            while idx < data.endIndex {
                if data[idx] == 0x65 {
                    idx = data.index(after: idx)
                    dictClosed = true
                    break
                }
                guard let kr = readBencodeStringRange(data, idx: &idx) else { return nil }
                let kd = data.subdata(in: kr)
                guard seenKeys.insert(kd).inserted else { return nil }

                switch String(data: kd, encoding: .utf8) {
                case "length":
                    guard let v = readBencodeInt64(data, idx: &idx), v >= 0 else { return nil }
                    length = v
                case "path":
                    guard let p = readPathComponentsList(data, idx: &idx) else { return nil }
                    pathParts = p
                case "path.utf-8":
                    guard let p = readPathComponentsList(data, idx: &idx) else { return nil }
                    utf8Parts = p
                case "attr":
                    guard let r = readBencodeStringRange(data, idx: &idx),
                          let s = String(data: data.subdata(in: r), encoding: .utf8) else { return nil }
                    if s.contains("l") { return nil } // reject symlinks
                    attrStr = s
                case "symlink path":
                    return nil // reject symlinks
                default:
                    guard skipBencodeValue(data, idx: &idx, depth: depth + 2) else { return nil }
                }
            }
            guard dictClosed, let len = length, let bestPath = (utf8Parts ?? pathParts), !bestPath.isEmpty else {
                return nil
            }
            let isPadding = attrStr?.contains("p") ?? false
            records.append(V1FileRecord(path: bestPath, length: len, isPadding: isPadding))
        }
        guard closed, !records.isEmpty else { return nil }
        return records
    }

    private static func readPathComponentsList(_ data: Data, idx: inout Data.Index) -> [String]? {
        guard idx < data.endIndex, data[idx] == 0x6C else { return nil }
        idx = data.index(after: idx)
        var out: [String] = []
        var closed = false
        while idx < data.endIndex {
            if data[idx] == 0x65 {
                idx = data.index(after: idx)
                closed = true
                break
            }
            guard out.count < maxBencodeDepth,
                  let r = readBencodeStringRange(data, idx: &idx),
                  let comp = validateCanonicalPathComponent(data.subdata(in: r), rejectOuterWhitespace: false) else {
                return nil
            }
            out.append(comp)
        }
        guard closed, !out.isEmpty else { return nil }
        return out
    }

    private static func validateV2FileTree(
        _ data: Data,
        range: Range<Data.Index>,
        pieceLength: Int64,
        depth: Int,
        pathPrefix: [String],
        v2Offset: inout Int64,
        fileCount: inout Int,
        seenLowerFiles: inout Set<String>,
        seenLowerDirs: inout Set<String>,
        filesOut: inout [V2FileRecord],
        expectedLayers: inout [Data: Int64]
    ) -> Bool {
        guard depth <= maxBencodeDepth else { return false }
        var idx = range.lowerBound
        guard idx < range.upperBound, data[idx] == 0x64 else { return false }
        idx = data.index(after: idx)

        var entries: [(key: Data, valRange: Range<Data.Index>)] = []
        var seenKeys = Set<Data>()
        var closed = false

        while idx < range.upperBound {
            if data[idx] == 0x65 {
                idx = data.index(after: idx)
                closed = true
                break
            }
            guard let kr = readBencodeStringRange(data, idx: &idx) else { return false }
            let kd = data.subdata(in: kr)
            guard seenKeys.insert(kd).inserted else { return false }
            let valStart = idx
            guard skipBencodeValue(data, idx: &idx, depth: depth + 1), idx <= range.upperBound else {
                return false
            }
            entries.append((kd, valStart..<idx))
        }
        guard closed, idx == range.upperBound, !entries.isEmpty else { return false }

        if let leafEntry = entries.first(where: { $0.key.isEmpty }) {
            guard entries.count == 1, !pathPrefix.isEmpty else { return false }
            return validateV2LeafFile(
                data,
                range: leafEntry.valRange,
                pieceLength: pieceLength,
                pathPrefix: pathPrefix,
                v2Offset: &v2Offset,
                fileCount: &fileCount,
                seenLowerFiles: &seenLowerFiles,
                seenLowerDirs: &seenLowerDirs,
                filesOut: &filesOut,
                expectedLayers: &expectedLayers
            )
        }

        if !pathPrefix.isEmpty {
            let dirLower = pathPrefix.joined(separator: "/").lowercased()
            guard !seenLowerFiles.contains(dirLower) else { return false }
            seenLowerDirs.insert(dirLower)
        }

        entries.sort { $0.key.lexicographicallyPrecedes($1.key) }
        for entry in entries {
            guard let comp = validateCanonicalPathComponent(entry.key, rejectOuterWhitespace: false) else {
                return false
            }
            guard validateV2FileTree(
                data,
                range: entry.valRange,
                pieceLength: pieceLength,
                depth: depth + 1,
                pathPrefix: pathPrefix + [comp],
                v2Offset: &v2Offset,
                fileCount: &fileCount,
                seenLowerFiles: &seenLowerFiles,
                seenLowerDirs: &seenLowerDirs,
                filesOut: &filesOut,
                expectedLayers: &expectedLayers
            ) else {
                return false
            }
        }
        return true
    }

    private static func validateV2LeafFile(
        _ data: Data,
        range: Range<Data.Index>,
        pieceLength: Int64,
        pathPrefix: [String],
        v2Offset: inout Int64,
        fileCount: inout Int,
        seenLowerFiles: inout Set<String>,
        seenLowerDirs: inout Set<String>,
        filesOut: inout [V2FileRecord],
        expectedLayers: inout [Data: Int64]
    ) -> Bool {
        guard fileCount < maxMetadataFileCount else { return false }
        var idx = range.lowerBound
        guard idx < range.upperBound, data[idx] == 0x64 else { return false }
        idx = data.index(after: idx)

        var seenKeys = Set<Data>()
        var length: Int64?
        var piecesRoot: Data?
        var closed = false

        while idx < range.upperBound {
            if data[idx] == 0x65 {
                idx = data.index(after: idx)
                closed = true
                break
            }
            guard let kr = readBencodeStringRange(data, idx: &idx) else { return false }
            let kd = data.subdata(in: kr)
            guard seenKeys.insert(kd).inserted else { return false }
            switch String(data: kd, encoding: .utf8) {
            case "length":
                guard let v = readBencodeInt64(data, idx: &idx), v >= 0 else { return false }
                length = v
            case "pieces root":
                guard let r = readBencodeStringRange(data, idx: &idx) else { return false }
                piecesRoot = data.subdata(in: r)
            case "attr":
                guard let r = readBencodeStringRange(data, idx: &idx),
                      let s = String(data: data.subdata(in: r), encoding: .utf8) else { return false }
                if s.contains("l") || s.contains("p") { return false }
            case "symlink path":
                return false
            default:
                guard skipBencodeValue(data, idx: &idx, depth: maxBencodeDepth - 1) else { return false }
            }
        }
        guard closed, idx == range.upperBound, let len = length else { return false }

        if len > 0 {
            guard let root = piecesRoot, root.count == 32 else { return false }
        } else {
            if let root = piecesRoot, !root.isEmpty { return false }
        }

        let lowerFile = pathPrefix.joined(separator: "/").lowercased()
        guard !seenLowerDirs.contains(lowerFile), seenLowerFiles.insert(lowerFile).inserted else {
            return false
        }
        fileCount += 1
        filesOut.append(V2FileRecord(path: pathPrefix, length: len, offset: v2Offset))

        let (sum1, ov1) = len.addingReportingOverflow(pieceLength - 1)
        if ov1 { return false }
        let filePieces = sum1 / pieceLength
        let (alignedBytes, ov2) = filePieces.multipliedReportingOverflow(by: pieceLength)
        if ov2 { return false }
        let (nextOffset, ov3) = v2Offset.addingReportingOverflow(alignedBytes)
        if ov3 { return false }
        v2Offset = nextOffset

        if len > pieceLength, let root = piecesRoot {
            let (layerBytes, ov4) = filePieces.multipliedReportingOverflow(by: 32)
            if ov4 || layerBytes <= 0 || layerBytes > maxTorrentMetaSize { return false }
            if let existing = expectedLayers[root] {
                if existing != layerBytes { return false }
            } else {
                expectedLayers[root] = layerBytes
            }
        }
        return true
    }

    private static func validatePieceLayersDict(
        data: Data,
        range: Range<Data.Index>?,
        expectedLayers: [Data: Int64]
    ) -> Bool {
        guard let range else {
            return expectedLayers.isEmpty
        }
        var idx = range.lowerBound
        guard idx < range.upperBound, data[idx] == 0x64 else { return false }
        idx = data.index(after: idx)

        var seenKeys = Set<Data>()
        var totalLayerBytes: Int64 = 0
        var closed = false

        while idx < range.upperBound {
            if data[idx] == 0x65 {
                idx = data.index(after: idx)
                closed = true
                break
            }
            guard let kr = readBencodeStringRange(data, idx: &idx),
                  let vr = readBencodeStringRange(data, idx: &idx) else { return false }
            let key = data.subdata(in: kr)
            guard key.count == 32,
                  seenKeys.insert(key).inserted,
                  let expectedBytes = expectedLayers[key] else {
                return false
            }
            let valLen = Int64(data.distance(from: vr.lowerBound, to: vr.upperBound))
            guard valLen == expectedBytes else { return false }
            totalLayerBytes += valLen
            guard totalLayerBytes <= maxTorrentMetaSize else { return false }
        }
        return closed && idx == range.upperBound && seenKeys.count == expectedLayers.count
    }

    private static func validateCanonicalPathComponent(_ raw: Data, rejectOuterWhitespace: Bool) -> String? {
        guard let str = String(data: raw, encoding: .utf8), !str.isEmpty else { return nil }
        if str == "." || str == ".." { return nil }
        for scalar in str.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || scalar == "/" || scalar == "\\" {
                return nil
            }
        }
        if rejectOuterWhitespace, str.trimmingCharacters(in: .whitespacesAndNewlines) != str {
            return nil
        }
        return str
    }

    private static func readBencodeInt64(_ data: Data, idx: inout Data.Index) -> Int64? {
        guard idx < data.endIndex, data[idx] == 0x69 else { return nil } // 'i'
        let start = idx
        idx = data.index(after: idx)
        guard idx < data.endIndex else { return nil }
        if data[idx] == 0x2D { // '-'
            idx = data.index(after: idx)
            guard idx < data.endIndex, data[idx] != 0x30 else { return nil }
        }
        let numStart = idx
        while idx < data.endIndex && data[idx] >= 48 && data[idx] <= 57 {
            idx = data.index(after: idx)
        }
        guard idx > numStart, idx < data.endIndex, data[idx] == 0x65 else { return nil }
        if idx - numStart > 1 && data[numStart] == 48 { return nil }
        let numRange = data.index(after: start)..<idx
        idx = data.index(after: idx)
        guard let numStr = String(data: data.subdata(in: numRange), encoding: .ascii),
              let val = Int64(numStr) else {
            return nil
        }
        return val
    }

    private static func readBencodeStringRange(_ data: Data, idx: inout Data.Index) -> Range<Data.Index>? {
        guard idx < data.endIndex else { return nil }
        let lenStart = idx
        while idx < data.endIndex && data[idx] >= 48 && data[idx] <= 57 {
            idx = data.index(after: idx)
        }
        guard idx > lenStart, idx < data.endIndex, data[idx] == 0x3A else { return nil } // ':'
        let lenBytes = data[lenStart..<idx]
        if lenBytes.count > 1, lenBytes.first == 48 { return nil } // leading zero in length
        guard let lenStr = String(data: lenBytes, encoding: .ascii),
              let len = Int(lenStr), len >= 0 else {
            return nil
        }
        idx = data.index(after: idx) // skip ':'
        guard data.distance(from: idx, to: data.endIndex) >= len else { return nil }
        let strStart = idx
        idx = data.index(idx, offsetBy: len)
        return strStart..<idx
    }

    private static func skipBencodeValue(_ data: Data, idx: inout Data.Index, depth: Int) -> Bool {
        guard depth <= maxBencodeDepth, idx < data.endIndex else { return false }
        let tag = data[idx]
        switch tag {
        case 0x69: // 'i'
            return readBencodeInt64(data, idx: &idx) != nil

        case 48...57: // string
            return readBencodeStringRange(data, idx: &idx) != nil

        case 0x6C: // 'l'
            idx = data.index(after: idx)
            while idx < data.endIndex {
                if data[idx] == 0x65 {
                    idx = data.index(after: idx)
                    return true
                }
                guard skipBencodeValue(data, idx: &idx, depth: depth + 1) else { return false }
            }
            return false

        case 0x64: // 'd'
            idx = data.index(after: idx)
            while idx < data.endIndex {
                if data[idx] == 0x65 {
                    idx = data.index(after: idx)
                    return true
                }
                guard readBencodeStringRange(data, idx: &idx) != nil else { return false }
                guard skipBencodeValue(data, idx: &idx, depth: depth + 1) else { return false }
            }
            return false

        default:
            return false
        }
    }
}
