import SwiftUI
import AppKit
import Foundation
import CryptoKit
import Darwin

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
    case missingInfoDictionary
    case unsupportedMultiFile
    case invalidPieceLengthOrPieces
    case noWebSeedDeclared
    case insecureWebSeedURL(String)
    case redirectDisallowed(String)
    case networkError(String)
    case pieceHashMismatch(Int, String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case cancelled
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBencode(let msg):
            return "토렌트 파일 형식 오류: \(msg)"
        case .missingInfoDictionary:
            return "토렌트 필수 정보(info 딕셔너리)가 누락되었습니다."
        case .unsupportedMultiFile:
            return "다중 파일(멀티파일) 토렌트는 지원되지 않습니다. 단일 파일 토렌트만 지원합니다."
        case .invalidPieceLengthOrPieces:
            return "조각(piece) 정보 또는 길이가 올바르지 않습니다."
        case .noWebSeedDeclared:
            return "BEP19 웹 시드(url-list) 주소가 선언되어 있지 않습니다. P2P 피어 연결은 차단되어 있습니다."
        case .insecureWebSeedURL(let msg):
            return "보안 정책 위반: \(msg)"
        case .redirectDisallowed(let msg):
            return "리디렉션 차단: \(msg)"
        case .networkError(let msg):
            return "다운로드 네트워크 오류: \(msg)"
        case .pieceHashMismatch(let index, let expected):
            return "\(index)번째 조각 해시(SHA1) 불일치: 파일이 손상되었거나 위변조되었습니다."
        case .sizeMismatch(let exp, let act):
            return "파일 크기 불일치 (예상: \(exp)바이트, 수신: \(act)바이트)"
        case .cancelled:
            return "다운로드가 사용자에 의해 취소되었습니다."
        case .writeFailed(let msg):
            return "파일 저장 오류: \(msg)"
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

// MARK: - Parsed Torrent Metadata

public struct WebSeedTorrentMetadata {
    public let name: String
    public let totalLength: Int64
    public let pieceLength: Int64
    public let pieceHashes: [Data]
    public let webSeedURLs: [URL]

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalLength, countStyle: .file)
    }
}

public enum TorrentParser {
    public static let maxTorrentFileSize: Int64 = 10 * 1024 * 1024 // 10MB cap on .torrent files
    public static let maxPieceCount: Int64 = 200_000 // 200k pieces (~4MB memory for hashes)

    public static func parseWebSeedTorrent(fileURL: URL) throws -> WebSeedTorrentMetadata {
        // Step 1: Bound file size BEFORE reading, bounded reads even if source grows
        guard fileURL.isFileURL else {
            throw WebSeedTorrentError.invalidBencode("로컬 파일 URL이 아닙니다.")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard let fileSizeNumber = attrs[.size] as? NSNumber else {
            throw WebSeedTorrentError.invalidBencode("파일 크기를 확인할 수 없습니다.")
        }
        let fileSizeBytes = fileSizeNumber.int64Value
        guard fileSizeBytes > 0 && fileSizeBytes <= maxTorrentFileSize else {
            throw WebSeedTorrentError.invalidBencode("토렌트 파일 크기가 유효 범위를 벗어났습니다 (0 ~ 10MB).")
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        // Bounded read: read at most maxTorrentFileSize + 1 bytes to detect if source grew concurrently
        let maxToRead = Int(maxTorrentFileSize) + 1
        guard let data = try handle.read(upToCount: maxToRead), !data.isEmpty else {
            throw WebSeedTorrentError.invalidBencode("토렌트 파일 데이터가 비어 있습니다.")
        }
        guard data.count <= Int(maxTorrentFileSize) else {
            throw WebSeedTorrentError.invalidBencode("토렌트 파일이 읽는 중 허용 한도(10MB)를 초과하여 증가했습니다.")
        }

        var parser = BencodeParser(data: data)
        let root = try parser.parse()

        guard let rootDict = root.asDict else {
            throw WebSeedTorrentError.invalidBencode("루트가 딕셔너리가 아닙니다.")
        }
        guard let info = rootDict["info"]?.asDict else {
            throw WebSeedTorrentError.missingInfoDictionary
        }

        // Multi-file check: files list in info
        if info["files"] != nil {
            throw WebSeedTorrentError.unsupportedMultiFile
        }

        guard let length = info["length"]?.asInt, length > 0 else {
            throw WebSeedTorrentError.invalidBencode("파일 크기(length)가 없거나 0 이하입니다.")
        }

        let rawName = info["name"]?.asString ?? fileURL.deletingPathExtension().lastPathComponent
        let sanitizedName = (rawName as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = sanitizedName.isEmpty ? "download.bin" : sanitizedName

        guard let pieceLength = info["piece length"]?.asInt, pieceLength > 0 else {
            throw WebSeedTorrentError.invalidPieceLengthOrPieces
        }

        guard case .string(let piecesData) = info["pieces"] ?? .int(0),
              piecesData.count % 20 == 0, piecesData.count > 0 else {
            throw WebSeedTorrentError.invalidPieceLengthOrPieces
        }

        let actualPiecesCount64 = Int64(piecesData.count / 20)
        guard actualPiecesCount64 <= maxPieceCount else {
            throw WebSeedTorrentError.invalidPieceLengthOrPieces
        }

        // Overflow-safe pieces count calculation:
        // totalPieces = (length / pieceLength) + ((length % pieceLength == 0) ? 0 : 1)
        let fullPieces = length / pieceLength
        let rem = length % pieceLength
        let expectedPiecesCount64: Int64
        if rem == 0 {
            expectedPiecesCount64 = fullPieces
        } else {
            if fullPieces == Int64.max {
                throw WebSeedTorrentError.invalidPieceLengthOrPieces
            }
            expectedPiecesCount64 = fullPieces + 1
        }

        guard actualPiecesCount64 == expectedPiecesCount64 else {
            throw WebSeedTorrentError.invalidPieceLengthOrPieces
        }

        guard expectedPiecesCount64 <= Int64(Int.max) else {
            throw WebSeedTorrentError.invalidPieceLengthOrPieces
        }
        let expectedPiecesCount = Int(expectedPiecesCount64)

        var hashes: [Data] = []
        hashes.reserveCapacity(expectedPiecesCount)
        for i in 0..<expectedPiecesCount {
            let offset = i * 20
            hashes.append(piecesData.subdata(in: offset..<(offset + 20)))
        }

        // Extract BEP 19 url-list
        var extractedURLs: [URL] = []
        if let urlListVal = rootDict["url-list"] {
            switch urlListVal {
            case .string(let singleURLData):
                if let str = String(data: singleURLData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let u = URL(string: str) {
                    extractedURLs.append(u)
                }
            case .list(let list):
                for item in list {
                    if case .string(let itemData) = item,
                       let str = String(data: itemData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       let u = URL(string: str) {
                        extractedURLs.append(u)
                    }
                }
            default:
                break
            }
        }

        // Validate web seeds strictly: HTTPS only, reject user/password, fragments, non-HTTPS
        var validHttpsSeeds: [URL] = []
        for u in extractedURLs {
            guard let scheme = u.scheme?.lowercased(), scheme == "https" else {
                continue
            }
            guard let host = u.host, !host.isEmpty else {
                continue
            }
            guard u.user == nil && u.password == nil else {
                continue // Embedded credentials disallowed
            }
            guard u.fragment == nil else {
                continue // URL fragments disallowed
            }
            // If url ends with a slash, BEP19 appends info.name
            let resolvedURL: URL
            if u.path.hasSuffix("/") {
                resolvedURL = u.appendingPathComponent(name)
            } else {
                resolvedURL = u
            }
            validHttpsSeeds.append(resolvedURL)
        }

        guard !validHttpsSeeds.isEmpty else {
            throw WebSeedTorrentError.noWebSeedDeclared
        }

        return WebSeedTorrentMetadata(
            name: name,
            totalLength: length,
            pieceLength: pieceLength,
            pieceHashes: hashes,
            webSeedURLs: validHttpsSeeds
        )
    }
}

// MARK: - Ephemeral Anonymous HTTPS Downloader with Strict Origin Enforce

public final class WebSeedDownloadSession: NSObject, URLSessionTaskDelegate, URLSessionDataDelegate {
    public let targetURL: URL
    public let expectedOriginHost: String
    public let expectedOriginPort: Int?
    private var session: URLSession!
    private var dataTask: URLSessionDataTask?

    private let totalExpectedLength: Int64
    private let pieceLength: Int64
    private let pieceHashes: [Data]
    private let destinationFileURL: URL
    private let partialFileURL: URL

    private var fileDescriptor: Int32 = -1
    private var receivedBytes: Int64 = 0

    // Streaming SHA1 state for memory-bounded incremental hashing
    private var activeHasher: Insecure.SHA1
    private var currentPieceBytesProcessed: Int64 = 0
    private var currentPieceIndex: Int = 0

    public var onProgress: ((Double, Int64, Int64) -> Void)?
    public var onCompletion: ((Result<URL, Error>) -> Void)?

    private var isCancelled = false
    private var hasTerminated = false
    private let queue = DispatchQueue(label: "com.hantool.webseed.downloader")

    public init(
        targetURL: URL,
        totalLength: Int64,
        pieceLength: Int64,
        pieceHashes: [Data],
        destinationFileURL: URL
    ) throws {
        guard let scheme = targetURL.scheme?.lowercased(), scheme == "https" else {
            throw WebSeedTorrentError.insecureWebSeedURL("오직 안전한 HTTPS 웹 시드 주소만 허용됩니다.")
        }
        guard let host = targetURL.host?.lowercased(), !host.isEmpty else {
            throw WebSeedTorrentError.insecureWebSeedURL("웹 시드 호스트 주소가 올바르지 않습니다.")
        }
        guard targetURL.user == nil && targetURL.password == nil else {
            throw WebSeedTorrentError.insecureWebSeedURL("URL에 사용자 이름이나 비밀번호가 포함될 수 없습니다.")
        }
        guard targetURL.fragment == nil else {
            throw WebSeedTorrentError.insecureWebSeedURL("URL에 프래그먼트가 포함될 수 없습니다.")
        }
        guard pieceLength > 0, totalLength > 0 else {
            throw WebSeedTorrentError.invalidPieceLengthOrPieces
        }

        self.targetURL = targetURL
        self.expectedOriginHost = host
        self.expectedOriginPort = targetURL.port
        self.totalExpectedLength = totalLength
        self.pieceLength = pieceLength
        self.pieceHashes = pieceHashes
        self.destinationFileURL = destinationFileURL

        // Temp file is placed in the SAME DIRECTORY as destinationFileURL to ensure same filesystem volume
        let destDir = destinationFileURL.deletingLastPathComponent()
        let uniqueID = UUID().uuidString
        self.partialFileURL = destDir.appendingPathComponent(".ht_tmp_\(uniqueID).download")

        self.activeHasher = Insecure.SHA1()

        super.init()

        // Ephemeral configuration: no credentials, no shared cookie storage, no cache, no auth reuse
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public func start() {
        queue.async {
            guard !self.isCancelled && !self.hasTerminated else { return }
            do {
                // Exclusive create with POSIX open(O_CREAT | O_EXCL | O_WRONLY, 0600)
                let cPath = self.partialFileURL.path.cString(using: .utf8)!
                let fd = Darwin.open(cPath, O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR)
                guard fd >= 0 else {
                    let err = errno
                    throw WebSeedTorrentError.writeFailed("임시 파일 독점 생성(0600) 실패 (errno: \(err))")
                }
                self.fileDescriptor = fd

                var request = URLRequest(url: self.targetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                request.httpMethod = "GET"
                request.setValue(nil, forHTTPHeaderField: "Cookie")
                request.setValue(nil, forHTTPHeaderField: "Authorization")
                request.setValue("HanTool-WebSeed/1.37.2 (macOS; Ephemeral-Anonymous)", forHTTPHeaderField: "User-Agent")

                let task = self.session.dataTask(with: request)
                self.dataTask = task
                task.resume()
            } catch {
                self.finishWithFailure(WebSeedTorrentError.writeFailed("임시 파일 생성 실패: \(error.localizedDescription)"))
            }
        }
    }

    public func cancel() {
        queue.async {
            guard !self.isCancelled && !self.hasTerminated else { return }
            self.isCancelled = true
            self.dataTask?.cancel()
            self.session.invalidateAndCancel()
            self.closeFile()
            self.cleanPartial()
            self.finishWithFailure(WebSeedTorrentError.cancelled)
        }
    }

    private func cleanPartial() {
        if fileDescriptor >= 0 {
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
        let cPath = partialFileURL.path.cString(using: .utf8)!
        Darwin.unlink(cPath)
    }

    private func closeFile() {
        if fileDescriptor >= 0 {
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
    }

    private func finishWithSuccess(_ url: URL) {
        guard !hasTerminated else { return }
        hasTerminated = true
        session.finishTasksAndInvalidate()
        onCompletion?(.success(url))
        onCompletion = nil
        onProgress = nil
    }

    private func finishWithFailure(_ err: Error) {
        guard !hasTerminated else { return }
        hasTerminated = true
        isCancelled = true
        closeFile()
        cleanPartial()
        session.invalidateAndCancel()
        onCompletion?(.failure(err))
        onCompletion = nil
        onProgress = nil
    }

    // MARK: - URLSession Delegates (Strict Redirect, Auth Rejection & Origin Check)

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Unconditionally reject all redirects
        completionHandler(nil)
        queue.async {
            self.finishWithFailure(WebSeedTorrentError.redirectDisallowed("모든 HTTP 리디렉션은 보안상 무조건 거절됩니다."))
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Reject all authentication challenges except default system TLS server trust
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.rejectProtectionSpace, nil)
        }
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        // Verify response host and port exactly match confirmed web seed
        if let respURL = response.url {
            let respHost = respURL.host?.lowercased()
            let respPort = respURL.port
            if respHost != self.expectedOriginHost || respPort != self.expectedOriginPort {
                completionHandler(.cancel)
                queue.async {
                    self.finishWithFailure(WebSeedTorrentError.insecureWebSeedURL("응답 호스트 또는 포트 불일치"))
                }
                return
            }
        }

        if let http = response as? HTTPURLResponse {
            guard (200...299).contains(http.statusCode) else {
                completionHandler(.cancel)
                let error = WebSeedTorrentError.networkError("서버 응답 오류 (HTTP 상태 코드 \(http.statusCode))")
                queue.async {
                    self.finishWithFailure(error)
                }
                return
            }
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.async {
            guard !self.isCancelled && !self.hasTerminated else { return }

            let chunkSize = Int64(data.count)
            // Overflow-safe check: receivedBytes + chunkSize <= totalExpectedLength
            if chunkSize > (self.totalExpectedLength - self.receivedBytes) {
                self.finishWithFailure(WebSeedTorrentError.sizeMismatch(expected: self.totalExpectedLength, actual: self.receivedBytes + chunkSize))
                self.dataTask?.cancel()
                return
            }
            self.receivedBytes += chunkSize

            // Write chunk to file via POSIX write loop
            guard self.fileDescriptor >= 0 else {
                self.finishWithFailure(WebSeedTorrentError.writeFailed("파일 디스크립터가 유효하지 않습니다."))
                self.dataTask?.cancel()
                return
            }

            let writeSuccess = data.withUnsafeBytes { rawBuffer -> Bool in
                guard let baseAddress = rawBuffer.baseAddress else { return true }
                var bytesWritten = 0
                let totalToWrite = rawBuffer.count
                while bytesWritten < totalToWrite {
                    let w = Darwin.write(self.fileDescriptor, baseAddress.advanced(by: bytesWritten), totalToWrite - bytesWritten)
                    if w <= 0 {
                        return false
                    }
                    bytesWritten += w
                }
                return true
            }

            guard writeSuccess else {
                let err = errno
                self.finishWithFailure(WebSeedTorrentError.writeFailed("임시 파일 기록 오류 (errno: \(err))"))
                self.dataTask?.cancel()
                return
            }

            // Incremental streaming SHA1 piece hash verification (bounded memory)
            var offset = 0
            while offset < data.count && self.currentPieceIndex < self.pieceHashes.count {
                let isLastPiece = (self.currentPieceIndex == self.pieceHashes.count - 1)
                let expectedPieceSize64: Int64
                if isLastPiece {
                    let remainder = self.totalExpectedLength % self.pieceLength
                    expectedPieceSize64 = (remainder == 0) ? self.pieceLength : remainder
                } else {
                    expectedPieceSize64 = self.pieceLength
                }

                let remainingForCurrentPiece64 = expectedPieceSize64 - self.currentPieceBytesProcessed
                guard remainingForCurrentPiece64 > 0 else {
                    self.finishWithFailure(WebSeedTorrentError.invalidPieceLengthOrPieces)
                    self.dataTask?.cancel()
                    return
                }

                let availableInChunk = data.count - offset
                let bytesToFeed = min(Int64(availableInChunk), remainingForCurrentPiece64)
                let subChunk = data.subdata(in: offset..<(offset + Int(bytesToFeed)))

                self.activeHasher.update(data: subChunk)
                self.currentPieceBytesProcessed += bytesToFeed
                offset += Int(bytesToFeed)

                if self.currentPieceBytesProcessed == expectedPieceSize64 {
                    // Finalize piece hash
                    let digest = self.activeHasher.finalize()
                    let expectedHash = self.pieceHashes[self.currentPieceIndex]

                    if Data(digest) != expectedHash {
                        let hexExpected = expectedHash.map { String(format: "%02x", $0) }.joined()
                        self.finishWithFailure(WebSeedTorrentError.pieceHashMismatch(self.currentPieceIndex + 1, hexExpected))
                        self.dataTask?.cancel()
                        return
                    }

                    // Reset hasher for next piece
                    self.activeHasher = Insecure.SHA1()
                    self.currentPieceBytesProcessed = 0
                    self.currentPieceIndex += 1
                }
            }

            let progressFraction = Double(self.receivedBytes) / Double(max(self.totalExpectedLength, 1))
            self.onProgress?(progressFraction, self.receivedBytes, self.totalExpectedLength)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.async {
            guard !self.isCancelled && !self.hasTerminated else { return }
            self.closeFile()

            if let error = error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    self.finishWithFailure(WebSeedTorrentError.cancelled)
                    return
                }
                self.finishWithFailure(WebSeedTorrentError.networkError(error.localizedDescription))
                return
            }

            // Verify final total length and all pieces checked
            if self.receivedBytes != self.totalExpectedLength {
                self.finishWithFailure(WebSeedTorrentError.sizeMismatch(expected: self.totalExpectedLength, actual: self.receivedBytes))
                return
            }

            if self.currentPieceIndex != self.pieceHashes.count || self.currentPieceBytesProcessed != 0 {
                self.finishWithFailure(WebSeedTorrentError.pieceHashMismatch(self.currentPieceIndex + 1, "미완료 조각"))
                return
            }

            // Commit atomic rename without replacing destination
            // Safe handle destination collision: RENAME_EXCL or link + unlink
            let targetDestinationURL = self.destinationFileURL
            var committed = false
            var finalCommittedURL = targetDestinationURL

            let cFrom = self.partialFileURL.path.cString(using: .utf8)!

            // Try direct atomic exclusive rename first
            let cTo = targetDestinationURL.path.cString(using: .utf8)!
            #if canImport(Darwin)
            let renameResult = Darwin.renamex_np(cFrom, cTo, UInt32(RENAME_EXCL))
            if renameResult == 0 {
                committed = true
            } else if errno == EEXIST {
                // Destination exists or concurrent collision! Safely generate collision-free unique name
                let saveDir = targetDestinationURL.deletingLastPathComponent()
                let ext = targetDestinationURL.pathExtension
                let base = targetDestinationURL.deletingPathExtension().lastPathComponent
                var counter = 1
                while counter < 10_000 && !committed {
                    let stamp = Int(Date().timeIntervalSince1970)
                    let candidateName = ext.isEmpty ? "\(base)_\(stamp)_\(counter)" : "\(base)_\(stamp)_\(counter).\(ext)"
                    let candidateURL = saveDir.appendingPathComponent(candidateName)
                    let cCand = candidateURL.path.cString(using: .utf8)!
                    if Darwin.renamex_np(cFrom, cCand, UInt32(RENAME_EXCL)) == 0 {
                        committed = true
                        finalCommittedURL = candidateURL
                        break
                    }
                    if errno != EEXIST {
                        break
                    }
                    counter += 1
                }
            }
            #else
            // Fallback link + unlink
            if Darwin.link(cFrom, cTo) == 0 {
                Darwin.unlink(cFrom)
                committed = true
            }
            #endif

            if committed {
                self.finishWithSuccess(finalCommittedURL)
            } else {
                let err = errno
                self.cleanPartial()
                self.finishWithFailure(WebSeedTorrentError.writeFailed("최종 파일 원자적 커밋 실패 (errno: \(err), 기존 파일 보존)"))
            }
        }
    }
}

// MARK: - SwiftUI View & Controller for Web Seed Download Flow

public struct WebSeedDownloadFlowView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.bkPalette) private var palette

    @State private var selectedTorrentURL: URL? = nil
    @State private var torrentMetadata: WebSeedTorrentMetadata? = nil
    @State private var selectedWebSeedURL: URL? = nil
    @State private var saveDirectoryURL: URL? = nil

    @State private var isDownloading = false
    @State private var downloadProgress: Double = 0.0
    @State private var downloadedBytes: Int64 = 0
    @State private var totalBytes: Int64 = 0
    @State private var errorMessage: String? = nil
    @State private var completedFileURL: URL? = nil

    @State private var downloaderSession: WebSeedDownloadSession? = nil

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("웹 시드 토렌트 다운로드 (P2P 비활성)")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(palette.textColor)
                    Text("피어나 트래커에 내 IP나 파일을 일절 공유하지 않고, 공식 HTTPS 웹 서버(BEP19)에서만 단독 다운로드합니다.")
                        .font(.system(size: 11))
                        .foregroundColor(palette.mutedColor)
                }
                Spacer()
                Button {
                    cancelAndDismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(palette.mutedColor)
                        .font(.system(size: 16))
                }
                .buttonStyle(.plain)
            }

            Divider()

            if let error = errorMessage {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                        Text("오류 안내")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.red)
                    }
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundColor(palette.textColor)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.1)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.3), lineWidth: 1))
            }

            if let completed = completedFileURL {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.system(size: 20))
                        Text("다운로드 및 무결성 검증 완료")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(palette.textColor)
                    }
                    Text("모든 조각의 SHA-1 해시 검증을 통과하여 안전하게 저장되었습니다.\n저장 경로: \(completed.path)")
                        .font(.system(size: 12))
                        .foregroundColor(palette.mutedColor)

                    HStack {
                        Button("Finder에서 보기") {
                            NSWorkspace.shared.activateFileViewerSelecting([completed])
                        }
                        .buttonStyle(.borderedProminent)

                        Spacer()

                        Button("닫기") {
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceColor))
            } else if isDownloading {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(torrentMetadata?.name ?? "다운로드 중...")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(palette.textColor)
                        Spacer()
                        Text("\(Int(downloadProgress * 100))%")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(palette.accentColor)
                    }

                    ProgressView(value: downloadProgress)
                        .progressViewStyle(.linear)

                    HStack {
                        Text("\(ByteCountFormatter.string(fromByteCount: downloadedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))")
                            .font(.system(size: 11))
                            .foregroundColor(palette.mutedColor)
                        Spacer()
                        Text("조각 해시 실시간 스트리밍 검증 중")
                            .font(.system(size: 10))
                            .foregroundColor(palette.mutedColor)
                    }

                    HStack {
                        Spacer()
                        Button("취소") {
                            cancelDownload()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceColor))
            } else {
                // File selection & Confirmation Step
                VStack(alignment: .leading, spacing: 14) {
                    // Step 1: Select torrent file
                    HStack(spacing: 12) {
                        Button("토렌트 파일(.torrent) 선택...") {
                            pickTorrentFile()
                        }
                        .buttonStyle(.borderedProminent)

                        if let meta = torrentMetadata {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(meta.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(palette.textColor)
                                Text("파일 크기: \(meta.formattedSize) · 조각 수: \(meta.pieceHashes.count)개")
                                    .font(.system(size: 11))
                                    .foregroundColor(palette.mutedColor)
                            }
                        } else {
                            Text("로컬 .torrent 파일을 선택하세요.")
                                .font(.system(size: 12))
                                .foregroundColor(palette.mutedColor)
                        }
                    }

                    if let meta = torrentMetadata {
                        // Notice about Destination Host & IP Visibility
                        VStack(alignment: .leading, spacing: 8) {
                            Text("웹 시드 연결 정보 및 개인정보 안내")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(palette.textColor)

                            if let seedURL = selectedWebSeedURL, let host = seedURL.host {
                                HStack(spacing: 4) {
                                    Text("다운로드 목적지 호스트:")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(palette.mutedColor)
                                    let hostText = seedURL.port != nil ? "\(host):\(seedURL.port!)" : host
                                    Text(hostText)
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(palette.accentColor)
                                }

                                Text("• 절대적 익명성은 제공되지 않으며, 해당 HTTPS 웹 시드 호스트(\(host)) 서버는 요청 수신 시 귀하의 공인 IP를 확인할 수 있습니다.\n• P2P 피어 참여나 DHT, 트래커 요청은 일절 발생하지 않습니다.")
                                    .font(.system(size: 11))
                                    .foregroundColor(palette.mutedColor)
                            }

                            if meta.webSeedURLs.count > 1 {
                                Picker("사용할 웹 시드 서버", selection: Binding(
                                    get: { selectedWebSeedURL ?? meta.webSeedURLs[0] },
                                    set: { selectedWebSeedURL = $0 }
                                )) {
                                    ForEach(meta.webSeedURLs, id: \.self) { u in
                                        let label = u.port != nil ? "\(u.host ?? u.absoluteString):\(u.port!)" : (u.host ?? u.absoluteString)
                                        Text(label).tag(u)
                                    }
                                }
                                .pickerStyle(.menu)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(palette.surface2Color))

                        // Step 2: Save Destination
                        HStack(spacing: 12) {
                            Button("저장 위치 변경...") {
                                pickSaveDirectory()
                            }
                            .buttonStyle(.bordered)

                            let destDir = saveDirectoryURL ?? defaultDownloadsURL()
                            Text("저장 폴더: \(destDir.path)")
                                .font(.system(size: 11))
                                .foregroundColor(palette.mutedColor)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        // Step 3: Start Button
                        HStack {
                            Spacer()
                            Button("안전하게 다운로드 시작") {
                                startDownload()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 580)
        .background(palette.bgColor)
    }

    private func defaultDownloadsURL() -> URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory())
    }

    private func pickTorrentFile() {
        errorMessage = nil
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [] // Allow any or .torrent extension
        panel.message = "오프라인으로 검사할 .torrent 파일을 선택하세요."
        panel.prompt = "선택"

        if panel.runModal() == .OK, let url = panel.url {
            selectedTorrentURL = url
            parseTorrent(url: url)
        }
    }

    private func parseTorrent(url: URL) {
        do {
            let meta = try TorrentParser.parseWebSeedTorrent(fileURL: url)
            self.torrentMetadata = meta
            self.selectedWebSeedURL = meta.webSeedURLs.first
        } catch {
            self.torrentMetadata = nil
            self.selectedWebSeedURL = nil
            self.errorMessage = error.localizedDescription
        }
    }

    private func pickSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"

        if panel.runModal() == .OK, let url = panel.url {
            saveDirectoryURL = url
        }
    }

    private func startDownload() {
        guard let meta = torrentMetadata, let webSeed = selectedWebSeedURL else { return }
        errorMessage = nil

        let saveDir = saveDirectoryURL ?? defaultDownloadsURL()
        // Prevent path traversal or unsafe file names
        let safeFileName = (meta.name as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let destinationURL = saveDir.appendingPathComponent(safeFileName)

        // Check if destination file already exists, don't overwrite blindly without safe handling
        var finalDestinationURL = destinationURL
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            let ext = destinationURL.pathExtension
            let base = destinationURL.deletingPathExtension().lastPathComponent
            let stamp = Int(Date().timeIntervalSince1970)
            let newName = ext.isEmpty ? "\(base)_\(stamp)" : "\(base)_\(stamp).\(ext)"
            finalDestinationURL = saveDir.appendingPathComponent(newName)
        }

        do {
            let session = try WebSeedDownloadSession(
                targetURL: webSeed,
                totalLength: meta.totalLength,
                pieceLength: meta.pieceLength,
                pieceHashes: meta.pieceHashes,
                destinationFileURL: finalDestinationURL
            )
            self.downloaderSession = session
            self.isDownloading = true
            self.downloadProgress = 0.0
            self.downloadedBytes = 0
            self.totalBytes = meta.totalLength

            session.onProgress = { progress, received, total in
                DispatchQueue.main.async {
                    self.downloadProgress = progress
                    self.downloadedBytes = received
                    self.totalBytes = total
                }
            }

            session.onCompletion = { result in
                DispatchQueue.main.async {
                    self.isDownloading = false
                    switch result {
                    case .success(let savedURL):
                        self.completedFileURL = savedURL
                    case .failure(let err):
                        self.errorMessage = err.localizedDescription
                    }
                }
            }

            session.start()
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    private func cancelDownload() {
        downloaderSession?.cancel()
        downloaderSession = nil
        isDownloading = false
    }

    private func cancelAndDismiss() {
        cancelDownload()
        dismiss()
    }
}
