import Foundation

// MARK: - Bencode Model & Minimal Defensive Decoder

public enum BencodeValue {
    case int(Int64)
    case string(Data)
    case list([BencodeValue])
    case dict([String: BencodeValue])

    public var asString: String? {
        if case .string(let data) = self {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    public var asInt: Int64? {
        if case .int(let v) = self {
            return v
        }
        return nil
    }

    public var asList: [BencodeValue]? {
        if case .list(let l) = self {
            return l
        }
        return nil
    }

    public var asDict: [String: BencodeValue]? {
        if case .dict(let d) = self {
            return d
        }
        return nil
    }
}

public enum WebSeedTorrentError: LocalizedError {
    case invalidBencode(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBencode(let msg):
            return "토렌트 파일 형식 오류: \(msg)"
        }
    }
}

public struct BencodeParser {
    private let data: Data
    private var index: Int = 0
    private var depth: Int = 0
    private var elementCount: Int = 0

    // Defense bounds
    private static let maxRecursionDepth = 64
    private static let maxTotalElements = 50_000
    private static let maxDigitCount = 19 // Int64.max has 19 decimal digits
    private static let maxStringLength = 10 * 1024 * 1024 // 10MB limit for any single string in torrent

    public init(data: Data) {
        self.data = data
    }

    public mutating func parse() throws -> BencodeValue {
        guard index < data.count else {
            throw WebSeedTorrentError.invalidBencode("데이터 끝에 도달했습니다.")
        }
        elementCount += 1
        if elementCount > Self.maxTotalElements {
            throw WebSeedTorrentError.invalidBencode("허용된 최대 Bencode 요소 수 초과")
        }

        let byte = data[index]
        if byte == UInt8(ascii: "i") {
            return try parseInteger()
        } else if byte == UInt8(ascii: "l") {
            return try parseList()
        } else if byte == UInt8(ascii: "d") {
            return try parseDictionary()
        } else if byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") {
            return try parseByteString()
        } else {
            throw WebSeedTorrentError.invalidBencode("알 수 없는 bencode 접두사: \(Character(UnicodeScalar(byte))) (offset \(index))")
        }
    }

    private mutating func parseInteger() throws -> BencodeValue {
        index += 1 // skip 'i'
        guard index < data.count else {
            throw WebSeedTorrentError.invalidBencode("정수 데이터 부족")
        }

        var isNegative = false
        if data[index] == UInt8(ascii: "-") {
            isNegative = true
            index += 1
            guard index < data.count else {
                throw WebSeedTorrentError.invalidBencode("음수 부호 뒤 숫자 누락")
            }
            if data[index] == UInt8(ascii: "0") {
                throw WebSeedTorrentError.invalidBencode("음수 0(-0)은 허용되지 않습니다.")
            }
        } else if data[index] == UInt8(ascii: "0") {
            index += 1
            guard index < data.count, data[index] == UInt8(ascii: "e") else {
                throw WebSeedTorrentError.invalidBencode("0으로 시작하는 정수 표현 오류 (선행 0 금지)")
            }
            index += 1 // skip 'e'
            return .int(0)
        }

        let digitStart = index
        var digitCount = 0
        var val: Int64 = 0

        while index < data.count && data[index] != UInt8(ascii: "e") {
            let b = data[index]
            guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else {
                throw WebSeedTorrentError.invalidBencode("정수에 올바르지 않은 문자 포함")
            }
            digitCount += 1
            if digitCount > Self.maxDigitCount {
                throw WebSeedTorrentError.invalidBencode("정수 자릿수 범위 초과")
            }
            let digit = Int64(b - UInt8(ascii: "0"))
            if isNegative {
                // val is negative or zero during construction
                // val * 10 - digit >= Int64.min
                if val < (Int64.min + digit) / 10 {
                    throw WebSeedTorrentError.invalidBencode("Int64 음수 언더플로 발생")
                }
                val = val * 10 - digit
            } else {
                // val * 10 + digit <= Int64.max
                if val > (Int64.max - digit) / 10 {
                    throw WebSeedTorrentError.invalidBencode("Int64 양수 오버플로 발생")
                }
                val = val * 10 + digit
            }
            index += 1
        }

        guard index > digitStart else {
            throw WebSeedTorrentError.invalidBencode("정수 숫자 누락")
        }
        guard index < data.count, data[index] == UInt8(ascii: "e") else {
            throw WebSeedTorrentError.invalidBencode("정수 끝 'e' 누락")
        }
        index += 1 // skip 'e'
        return .int(val)
    }

    private mutating func parseByteString() throws -> BencodeValue {
        let firstByte = data[index]
        if firstByte == UInt8(ascii: "0") {
            // Must be followed by ':'
            index += 1
            guard index < data.count, data[index] == UInt8(ascii: ":") else {
                throw WebSeedTorrentError.invalidBencode("길이 0 문자열 구분자 오류")
            }
            index += 1 // skip ':'
            return .string(Data())
        }

        var length: Int = 0
        var digitCount = 0

        while index < data.count && data[index] >= UInt8(ascii: "0") && data[index] <= UInt8(ascii: "9") {
            digitCount += 1
            if digitCount > 10 { // Int.max on 32/64-bit bounded
                throw WebSeedTorrentError.invalidBencode("문자열 길이 자릿수 초과")
            }
            let digit = Int(data[index] - UInt8(ascii: "0"))
            if length > (Int.max - digit) / 10 {
                throw WebSeedTorrentError.invalidBencode("문자열 길이 오버플로")
            }
            length = length * 10 + digit
            index += 1
        }

        guard digitCount > 0 else {
            throw WebSeedTorrentError.invalidBencode("문자열 길이 숫자 누락")
        }
        guard length >= 0 && length <= Self.maxStringLength else {
            throw WebSeedTorrentError.invalidBencode("문자열 길이가 비정상적이거나 상한 초과: \(length)")
        }
        guard index < data.count, data[index] == UInt8(ascii: ":") else {
            throw WebSeedTorrentError.invalidBencode("문자열 길이 구분자 ':' 누락")
        }
        index += 1 // skip ':'

        let remainingBytes = data.count - index
        guard remainingBytes >= length else {
            throw WebSeedTorrentError.invalidBencode("문자열 데이터 부족 (요청: \(length), 남음: \(remainingBytes))")
        }

        let strData = data.subdata(in: index..<(index + length))
        index += length
        return .string(strData)
    }

    private mutating func parseList() throws -> BencodeValue {
        guard depth < Self.maxRecursionDepth else {
            throw WebSeedTorrentError.invalidBencode("최대 재귀 깊이(\(Self.maxRecursionDepth)) 초과")
        }
        depth += 1
        defer { depth -= 1 }

        index += 1 // skip 'l'
        var items: [BencodeValue] = []
        while index < data.count && data[index] != UInt8(ascii: "e") {
            items.append(try parse())
        }
        guard index < data.count, data[index] == UInt8(ascii: "e") else {
            throw WebSeedTorrentError.invalidBencode("리스트 끝 'e' 누락")
        }
        index += 1 // skip 'e'
        return .list(items)
    }

    private mutating func parseDictionary() throws -> BencodeValue {
        guard depth < Self.maxRecursionDepth else {
            throw WebSeedTorrentError.invalidBencode("최대 재귀 깊이(\(Self.maxRecursionDepth)) 초과")
        }
        depth += 1
        defer { depth -= 1 }

        index += 1 // skip 'd'
        var dict: [String: BencodeValue] = [:]
        while index < data.count && data[index] != UInt8(ascii: "e") {
            guard case .string(let keyData) = try parseByteString() else {
                throw WebSeedTorrentError.invalidBencode("딕셔너리 키는 문자열이어야 합니다.")
            }
            let key = String(data: keyData, encoding: .utf8) ?? String(decoding: keyData, as: UTF8.self)
            if dict[key] != nil {
                throw WebSeedTorrentError.invalidBencode("중복된 딕셔너리 키 거절: \(key)")
            }
            let val = try parse()
            dict[key] = val
        }
        guard index < data.count, data[index] == UInt8(ascii: "e") else {
            throw WebSeedTorrentError.invalidBencode("딕셔너리 끝 'e' 누락")
        }
        index += 1 // skip 'e'
        return .dict(dict)
    }
}
