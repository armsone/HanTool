import Foundation

/// 네 손가락 스와이프 한 방향에 연결하는 동작. 저장 형식: {"kind": "...", "keyCode": N, "modifiers": N}.
public struct FourFingerSwipeAction: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case none, back, forward, close, missionControl, custom
    }

    /// 사용자 지정 단축키 조합에 쓸 수 있는 수식키 비트(NSEvent.ModifierFlags와 무관한 저장용 값).
    public static let commandBit = 1, optionBit = 2, controlBit = 4, shiftBit = 8

    public var kind: Kind = .none
    public var keyCode: Int = 0
    public var modifiers: Int = FourFingerSwipeAction.commandBit

    public init(_ kind: Kind = .none, keyCode: Int = 0, modifiers: Int = FourFingerSwipeAction.commandBit) {
        self.kind = kind
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    private enum CodingKeys: String, CodingKey { case kind, keyCode, modifiers }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // 알 수 없는 종류는 사용 안 함으로 안전하게 처리한다.
        let raw = try values.decodeIfPresent(String.self, forKey: .kind)
        kind = raw.flatMap(Kind.init(rawValue:)) ?? .none
        keyCode = try values.decodeIfPresent(Int.self, forKey: .keyCode) ?? 0
        modifiers = try values.decodeIfPresent(Int.self, forKey: .modifiers) ?? Self.commandBit
    }

    /// 수식키(⌘⌥⌃) 없이 글자 키만 보내면 입력창에 글자가 들어가므로 사용자 지정은 수식키가 하나 이상 있어야 실행한다.
    public var isRunnable: Bool {
        switch kind {
        case .none: return false
        case .custom: return keyCode >= 0 && keyCode <= 127 && modifiers & (Self.commandBit | Self.optionBit | Self.controlBit) != 0
        default: return true
        }
    }
}

public struct GuardPreferences: Codable, Equatable, Sendable {
    public var isEnabled = false
    public var trackpadProtectionEnabled = false
    public var blockPointerMovement = true
    public var blockClicks = true
    public var blockScrolling = true
    /// 키를 뗀 뒤 트랙패드 잠금을 해제하기까지의 시간(초).
    public var unlockDelaySeconds = GuardPreferences.defaultUnlockDelaySeconds {
        didSet { unlockDelaySeconds = Self.sanitizedUnlockDelay(unlockDelaySeconds) }
    }
    public static let unlockDelayRange: ClosedRange<Double> = 0.1...5.0
    public static let defaultUnlockDelaySeconds = 1.0

    /// 유한하지 않은 값은 기본값으로, 범위 밖 값은 경계로 맞추고 0.1초 단위로 정리한다.
    public static func sanitizedUnlockDelay(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return defaultUnlockDelaySeconds }
        let clamped = min(max(seconds, unlockDelayRange.lowerBound), unlockDelayRange.upperBound)
        return (clamped * 10).rounded() / 10
    }
    public var launchAtLogin = false
    public var restartProtectionAfterWake = true
    public var automaticallyRecoverFromHighLoad = true
    public var correctKoreanTypos = false
    public var preferKoreanTypoCorrection = false
    public var correctMixedAndRestoreEnglish = true
    public var continuousLanguageSwitching = true
    public var firstWordRecoveryEnabled = false
    public var firstWordRecoveryBundleIDs: [String] = ["com.openai.codex"]
    public var manualWordConversionEnabled = true
    public var sentenceTranslationEnabled = true
    public var personalDictionaryEnabled = true
    public var personalDictionaryAutoLearnEnabled = true
    public var activationRegion = ActivationRegion.default
    public var fourFingerSwipeEnabled = false
    // 기본값은 기존 고정 동작: 위 Mission Control · 아래 ⌘W · 왼쪽 ⌘] · 오른쪽 ⌘[
    public var fourFingerSwipeUp = FourFingerSwipeAction(.missionControl)
    public var fourFingerSwipeDown = FourFingerSwipeAction(.close)
    public var fourFingerSwipeLeft = FourFingerSwipeAction(.back)
    public var fourFingerSwipeRight = FourFingerSwipeAction(.forward)

    /// 전체 스위치가 켜져 있고 동작이 지정된 방향이 하나라도 있을 때만 제스처를 감시한다.
    public var fourFingerSwipeActive: Bool {
        fourFingerSwipeEnabled && [fourFingerSwipeUp, fourFingerSwipeDown, fourFingerSwipeLeft, fourFingerSwipeRight]
            .contains { $0.kind != .none }
    }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case trackpadProtectionEnabled
        case blockPointerMovement
        case blockClicks
        case blockScrolling
        case unlockDelaySeconds
        case launchAtLogin
        case restartProtectionAfterWake
        case automaticallyRecoverFromHighLoad
        case correctKoreanTypos
        case preferKoreanTypoCorrection
        case correctMixedAndRestoreEnglish
        case continuousLanguageSwitching
        case firstWordRecoveryEnabled
        case firstWordRecoveryBundleIDs
        case manualWordConversionEnabled
        case sentenceTranslationEnabled
        case personalDictionaryEnabled
        case personalDictionaryAutoLearnEnabled
        case activationRegion
        case fourFingerSwipeEnabled
        case fourFingerSwipeUp
        case fourFingerSwipeDown
        case fourFingerSwipeLeft
        case fourFingerSwipeRight
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        trackpadProtectionEnabled = try values.decodeIfPresent(Bool.self, forKey: .trackpadProtectionEnabled) ?? isEnabled
        blockPointerMovement = try values.decodeIfPresent(Bool.self, forKey: .blockPointerMovement) ?? true
        blockClicks = try values.decodeIfPresent(Bool.self, forKey: .blockClicks) ?? true
        blockScrolling = try values.decodeIfPresent(Bool.self, forKey: .blockScrolling) ?? true
        unlockDelaySeconds = Self.sanitizedUnlockDelay(
            (try? values.decodeIfPresent(Double.self, forKey: .unlockDelaySeconds)) ?? Self.defaultUnlockDelaySeconds
        )
        launchAtLogin = try values.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        restartProtectionAfterWake = try values.decodeIfPresent(Bool.self, forKey: .restartProtectionAfterWake) ?? true
        automaticallyRecoverFromHighLoad = try values.decodeIfPresent(Bool.self, forKey: .automaticallyRecoverFromHighLoad) ?? true
        correctKoreanTypos = try values.decodeIfPresent(Bool.self, forKey: .correctKoreanTypos) ?? false
        preferKoreanTypoCorrection = try values.decodeIfPresent(Bool.self, forKey: .preferKoreanTypoCorrection) ?? false
        correctMixedAndRestoreEnglish = try values.decodeIfPresent(Bool.self, forKey: .correctMixedAndRestoreEnglish) ?? true
        continuousLanguageSwitching = try values.decodeIfPresent(Bool.self, forKey: .continuousLanguageSwitching) ?? true
        firstWordRecoveryEnabled = try values.decodeIfPresent(Bool.self, forKey: .firstWordRecoveryEnabled) ?? false
        firstWordRecoveryBundleIDs = try values.decodeIfPresent([String].self, forKey: .firstWordRecoveryBundleIDs) ?? ["com.openai.codex"]
        manualWordConversionEnabled = try values.decodeIfPresent(Bool.self, forKey: .manualWordConversionEnabled) ?? correctKoreanTypos
        sentenceTranslationEnabled = try values.decodeIfPresent(Bool.self, forKey: .sentenceTranslationEnabled) ?? correctKoreanTypos
        personalDictionaryEnabled = try values.decodeIfPresent(Bool.self, forKey: .personalDictionaryEnabled) ?? true
        personalDictionaryAutoLearnEnabled = try values.decodeIfPresent(Bool.self, forKey: .personalDictionaryAutoLearnEnabled) ?? true
        activationRegion = try values.decodeIfPresent(ActivationRegion.self, forKey: .activationRegion) ?? .default
        fourFingerSwipeEnabled = try values.decodeIfPresent(Bool.self, forKey: .fourFingerSwipeEnabled) ?? false
        fourFingerSwipeUp = (try? values.decodeIfPresent(FourFingerSwipeAction.self, forKey: .fourFingerSwipeUp)) ?? FourFingerSwipeAction(.missionControl)
        fourFingerSwipeDown = (try? values.decodeIfPresent(FourFingerSwipeAction.self, forKey: .fourFingerSwipeDown)) ?? FourFingerSwipeAction(.close)
        fourFingerSwipeLeft = (try? values.decodeIfPresent(FourFingerSwipeAction.self, forKey: .fourFingerSwipeLeft)) ?? FourFingerSwipeAction(.back)
        fourFingerSwipeRight = (try? values.decodeIfPresent(FourFingerSwipeAction.self, forKey: .fourFingerSwipeRight)) ?? FourFingerSwipeAction(.forward)
    }
}
