import AppKit
import Carbon.HIToolbox
import CryptoKit
import Darwin

/// 오프라인 받아쓰기에서 고를 수 있는 인식 모델. 저장되는 raw 값(small, turbo-q5, turbo-q8)은 바꾸지 않는다.
/// 세 모델 모두 공식 ggerganov/whisper.cpp 저장소의 resolve/main 파일이며, 어느 것도 1,000,000,000바이트를 넘지 않는다.
enum HandyDictationModel: String, CaseIterable, Sendable {
    case small = "small"
    case turboQ5 = "turbo-q5"
    case turboQ8 = "turbo-q8"

    var fileName: String {
        switch self {
        case .small: return "ggml-small.bin"
        case .turboQ5: return "ggml-large-v3-turbo-q5_0.bin"
        case .turboQ8: return "ggml-large-v3-turbo-q8_0.bin"
        }
    }

    var byteCount: Int64 {
        switch self {
        case .small: return 487_601_967
        case .turboQ5: return 574_041_195
        case .turboQ8: return 874_188_075
        }
    }

    var sha256: String {
        switch self {
        case .small: return "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
        case .turboQ5: return "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
        case .turboQ8: return "317eb69c11673c9de1e1f0d459b253999804ec71ac4c23c17ecf5fbe24e259a1"
        }
    }

    var downloadURL: URL {
        URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(fileName)")!
    }

    var koreanName: String {
        switch self {
        case .small: return "Whisper Small (가볍고 빠름)"
        case .turboQ5: return "Large-v3 Turbo Q5 (추천 · 한국어 정확도↑)"
        case .turboQ8: return "Large-v3 Turbo Q8 (고정밀 · 가장 큼)"
        }
    }

    /// 확인 창 문장에 쓰는 짧은 이름
    var shortName: String {
        switch self {
        case .small: return "Whisper Small"
        case .turboQ5: return "Large-v3 Turbo Q5"
        case .turboQ8: return "Large-v3 Turbo Q8"
        }
    }

    var sizeLabel: String { "약 \(Int((Double(byteCount) / 1_000_000).rounded()))MB" }

    var detail: String {
        switch self {
        case .small: return "다국어 small. 가장 작고 빠르지만 짧은 한국어 말은 덜 정확할 수 있습니다."
        case .turboQ5: return "다국어 large-v3-turbo 5비트 양자화. 짧은 한국어 인식이 좋아 기본으로 추천합니다."
        case .turboQ8: return "다국어 large-v3-turbo 8비트 양자화. 정밀도가 가장 높고 용량도 가장 큽니다."
        }
    }
}

/// 인식 언어. 한국어 고정은 짧은 한국어 말을 다른 언어로 잘못 감지하는 일을 줄인다. 받아쓴 단어를 미리 넣지는 않는다.
enum HandyDictationLanguage: String, CaseIterable, Sendable {
    case korean = "ko"
    case auto = "auto"

    var whisperCode: String { rawValue }

    var koreanName: String {
        switch self {
        case .korean: return "한국어 고정"
        case .auto: return "자동 감지 (여러 언어)"
        }
    }

    /// 한국어 로케일이거나 현재 입력 소스가 한국어이면 ko, 아니면 auto.
    @MainActor
    static func systemDefault() -> HandyDictationLanguage {
        if Locale.preferredLanguages.first?.lowercased().hasPrefix("ko") == true { return .korean }
        if Locale.current.language.languageCode?.identifier == "ko" { return .korean }
        if let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
           let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceLanguages) {
            let array = Unmanaged<CFArray>.fromOpaque(raw).takeUnretainedValue() as NSArray
            if let langs = array as? [String], langs.contains(where: { $0.lowercased().hasPrefix("ko") }) { return .korean }
        }
        return .auto
    }
}

/// 모델 파일 저장소. 총 저장량(설치된 모델 + 이어받기 중인 .part)은 항상 maxTotalBytes 이하여야 한다.
/// 알려진 정확한 파일 이름(일반 파일, 심볼릭 링크 아님)만 다루며, 그 밖의 파일은 읽기만 하고 절대 지우거나 덮어쓰지 않는다.
enum HandyDictationModelStorage {
    static let maxTotalBytes: Int64 = 1_000_000_000

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("HanTool/HandyDictation", isDirectory: true)
    }

    static func url(for model: HandyDictationModel) -> URL {
        directory.appendingPathComponent(model.fileName)
    }

    enum Inspection: Sendable { case absent, verified, unrecognized }

    enum Plan: Sendable {
        case alreadyVerified
        case blockedTarget
        case blockedOther(HandyDictationModel)
        case ready(deleting: [HandyDictationModel])
    }

    // MARK: lstat 기반 조회 (심볼릭 링크를 따라가지 않는다)

    private static func attributes(_ url: URL) -> (type: FileAttributeType, size: Int64, mtime: Date?)? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = a[.type] as? FileAttributeType else { return nil }
        return (type, (a[.size] as? NSNumber)?.int64Value ?? 0, a[.modificationDate] as? Date)
    }

    /// 일반 파일이면 크기, 없거나 일반 파일이 아니면 nil
    static func regularSize(of model: HandyDictationModel) -> Int64? {
        guard let a = attributes(url(for: model)), a.type == .typeRegular else { return nil }
        return a.size
    }

    /// 파일이 있으나 모델로 인정할 수 없는 상태인지(링크·폴더·크기 불일치 포함) 포함해 해당 이름이 차지한 바이트
    private static func occupiedBytes(_ model: HandyDictationModel) -> Int64 {
        attributes(url(for: model))?.size ?? 0
    }

    /// 크기만 맞는지 빠르게 확인(메뉴 표시용). 해시는 계산하지 않는다.
    static func looksInstalled(_ model: HandyDictationModel) -> Bool {
        regularSize(of: model) == model.byteCount
    }

    // MARK: 검증

    /// 전체 SHA-256까지 확인한다(블로킹, 백그라운드에서 호출). 캐시 표식을 쓰지 않는다.
    static func inspect(_ model: HandyDictationModel) -> Inspection {
        guard let a = attributes(url(for: model)) else { return .absent }
        guard a.type == .typeRegular, a.size == model.byteCount,
              let r = sha256(of: url(for: model)), r.bytes == model.byteCount, r.digest == model.sha256
        else { return .unrecognized }
        return .verified
    }

    private static func stampKey(_ model: HandyDictationModel) -> String {
        model == .small ? "HandyDictationModelVerified" : "HandyDictationModelVerified.\(model.rawValue)"
    }

    private static func currentStamp(_ model: HandyDictationModel) -> String? {
        guard let a = attributes(url(for: model)), a.type == .typeRegular, let m = a.mtime else { return nil }
        return "\(a.size):\(Int(m.timeIntervalSince1970))"
    }

    /// 크기가 맞고 검증 표식이 같거나 SHA-256이 일치하면 true. 맞지 않는 파일은 지우지 않는다.
    static func quickReady(_ model: HandyDictationModel) -> Bool {
        guard let stamp = currentStamp(model), regularSize(of: model) == model.byteCount else { return false }
        if UserDefaults.standard.string(forKey: stampKey(model)) == stamp { return true }
        if inspect(model) == .verified {
            UserDefaults.standard.set(stamp, forKey: stampKey(model))
            return true
        }
        UserDefaults.standard.removeObject(forKey: stampKey(model))
        return false
    }

    static func markVerified(_ model: HandyDictationModel) {
        if let stamp = currentStamp(model) { UserDefaults.standard.set(stamp, forKey: stampKey(model)) }
    }

    static func invalidateStamp(_ model: HandyDictationModel) {
        UserDefaults.standard.removeObject(forKey: stampKey(model))
    }

    /// 파일을 O_NOFOLLOW 로 열어 해시한다. 읽은 바이트 수도 함께 돌려준다.
    static func sha256(of url: URL) -> (digest: String, bytes: Int64)? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = (try? h.read(upToCount: 1 << 20)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        return (hasher.finalize().map { String(format: "%02x", $0) }.joined(), total)
    }

    // MARK: 이어받기 조각(.part) — 앱이 만든 이름(.<모델 파일명>.<UUID>.part)만 인식

    static func ownPartialFiles() -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var result: [URL] = []
        for name in names where name.hasPrefix(".") && name.hasSuffix(".part") {
            for m in HandyDictationModel.allCases {
                let prefix = ".\(m.fileName)."
                guard name.hasPrefix(prefix) else { continue }
                let uuid = String(name.dropFirst(prefix.count).dropLast(".part".count))
                guard UUID(uuidString: uuid) != nil else { continue }
                let u = directory.appendingPathComponent(name)
                if let a = attributes(u), a.type == .typeRegular { result.append(u) }
            }
        }
        return result
    }

    /// 진행 중인 내려받기가 없을 때만 호출한다. 자기 이름 규칙의 일반 파일만 지운다.
    static func removeStalePartials() {
        for u in ownPartialFiles() { try? FileManager.default.removeItem(at: u) }
    }

    /// 한도에 산입되는 바이트: 알려진 모델 파일 이름이 차지한 크기(제외 모델 빼고) + 앱의 .part 조각
    static func bytesInUse(excluding: HandyDictationModel?) -> Int64 {
        var total: Int64 = 0
        for m in HandyDictationModel.allCases where m != excluding { total += occupiedBytes(m) }
        for u in ownPartialFiles() { total += attributes(u)?.size ?? 0 }
        return total
    }

    // MARK: 계획·삭제·게시

    /// 목표 모델을 한도 안에 받으려면 무엇이 필요한지 계산한다(블로킹: 백그라운드에서 호출).
    static func plan(for target: HandyDictationModel) -> Plan {
        switch inspect(target) {
        case .verified: return .alreadyVerified
        case .unrecognized: return .blockedTarget
        case .absent: break
        }
        removeStalePartials()
        var unknown: Int64 = 0
        var firstUnknown: HandyDictationModel?
        var deletable: [HandyDictationModel] = []
        for m in HandyDictationModel.allCases where m != target {
            switch inspect(m) {
            case .absent: continue
            case .verified: deletable.append(m)
            case .unrecognized:
                unknown += occupiedBytes(m)
                firstUnknown = firstUnknown ?? m
            }
        }
        var total = unknown + target.byteCount + deletable.reduce(0) { $0 + $1.byteCount }
        if total <= maxTotalBytes { return .ready(deleting: []) }
        if unknown + target.byteCount > maxTotalBytes { return .blockedOther(firstUnknown ?? target) }
        var toDelete: [HandyDictationModel] = []
        for m in deletable.sorted(by: { $0.byteCount > $1.byteCount }) where total > maxTotalBytes {
            toDelete.append(m); total -= m.byteCount
        }
        return .ready(deleting: toDelete)
    }

    /// 삭제 직전에 크기·SHA-256을 다시 전부 확인하고, 일치하는 정확한 일반 파일만 지운다.
    static func deleteVerified(_ models: [HandyDictationModel]) -> Bool {
        for m in models {
            guard inspect(m) == .verified else { return false }
            do { try FileManager.default.removeItem(at: url(for: m)) } catch { return false }
            invalidateStamp(m)
        }
        return true
    }

    /// 덮어쓰지 않고 .part 를 최종 이름으로 게시한다(이미 있으면 실패). 성공하면 .part 를 지운다.
    static func publish(part: URL, as model: HandyDictationModel) -> Bool {
        guard link(part.path, url(for: model).path) == 0 else { return false }
        unlink(part.path)
        return true
    }
}
