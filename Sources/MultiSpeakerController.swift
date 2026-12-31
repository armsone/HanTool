import AppKit
import AudioToolbox
import Combine
import CoreAudio
import HTTHTDCore

/// '스피커 동시 재생'에 쓰는 CoreAudio 접근. 상태가 없어 어느 스레드에서나 읽을 수 있다.
enum MultiSpeakerHAL {
    /// 한툴이 직접 만든 기기만 가리키는 UID 머리말.
    static let uidPrefix = "com.local.screentranslator.multispeaker."

    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func number(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var address = address(selector, scope)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func object(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> CFTypeRef? {
        var address = address(selector)
        var value: Unmanaged<CFTypeRef>?
        var size = UInt32(MemoryLayout<Unmanaged<CFTypeRef>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue()
    }

    static func uid(of device: AudioDeviceID) -> String? {
        object(device, kAudioDevicePropertyDeviceUID) as? String
    }

    static func name(of device: AudioDeviceID) -> String {
        object(device, kAudioObjectPropertyName) as? String ?? "이름 없는 출력"
    }

    static func device(uid: String) -> AudioDeviceID? {
        var address = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) {
            AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    static func defaultOutput() -> AudioDeviceID? {
        guard let device = number(system, kAudioHardwarePropertyDefaultOutputDevice), device != 0 else { return nil }
        return device
    }

    static func setDefaultOutput(_ device: AudioDeviceID) -> Bool {
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        var value = device
        return AudioObjectSetPropertyData(system, &address, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &value) == noErr
    }

    private static func allDevices() -> [AudioDeviceID] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return Array(devices.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }

    static func isAlive(_ device: AudioDeviceID) -> Bool {
        number(device, kAudioDevicePropertyDeviceIsAlive) == 1
    }

    /// 지금 연결된 실제 출력(통합·다중 출력·가상 기기는 제외).
    static func physicalOutputs() -> [(id: AudioDeviceID, uid: String, name: String)] {
        allDevices().compactMap { device in
            var streams = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeOutput)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size) == noErr, size > 0,
                  isAlive(device),
                  number(device, kAudioDevicePropertyIsHidden) != 1,
                  number(device, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioDevicePropertyScopeOutput) != 0,
                  let transport = number(device, kAudioDevicePropertyTransportType),
                  transport != kAudioDeviceTransportTypeAggregate,
                  transport != kAudioDeviceTransportTypeAutoAggregate,
                  transport != kAudioDeviceTransportTypeVirtual,
                  let uid = uid(of: device) else { return nil }
            return (device, uid, name(of: device))
        }
    }

    static func isBuiltIn(_ device: AudioDeviceID) -> Bool {
        number(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn
    }

    static func channelCount(of device: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Int {
        var address = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func canMute(_ device: AudioDeviceID) -> Bool {
        isSettable(device, kAudioDevicePropertyMute)
    }

    static func isStacked(_ device: AudioDeviceID) -> Bool {
        let composition = object(device, kAudioAggregateDevicePropertyComposition) as? [String: Any]
        return (composition?[kAudioAggregateDeviceIsStackedKey] as? NSNumber)?.boolValue == true
    }

    /// `device`가 한툴이 만든 동시 재생 기기일 때만 연결된 구성 출력을 돌려준다. 아니면 nil.
    static func ownedMembers(of device: AudioDeviceID) -> [AudioDeviceID]? {
        guard uid(of: device)?.hasPrefix(uidPrefix) == true else { return nil }
        let uids = object(device, kAudioAggregateDevicePropertyFullSubDeviceList) as? [String] ?? []
        return uids.compactMap { self.device(uid: $0) }
    }

    static func inputStreamCount(_ device: AudioDeviceID) -> Int {
        var address = address(kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioStreamID>.size
    }

    static func isAirPlay(_ device: AudioDeviceID) -> Bool {
        number(device, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeAirPlay
    }

    static func isBluetooth(_ device: AudioDeviceID) -> Bool {
        let transport = number(device, kAudioDevicePropertyTransportType)
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    // MARK: 기기별 음량·음소거

    /// macOS가 음량을 바꿀 수 있는 출력인지. false면 소프트웨어 믹싱으로만 조절된다.
    static func hasVolumeControl(_ device: AudioDeviceID) -> Bool {
        isSettable(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
    }

    private static func isSettable(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> Bool {
        var address = address(selector, kAudioDevicePropertyScopeOutput)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(device, &address)
            && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
    }

    /// macOS가 음량을 바꿀 수 없는 장치(HDMI 등)는 nil.
    static func volume(of device: AudioDeviceID) -> Float? {
        guard isSettable(device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume) else { return nil }
        var address = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    @discardableResult
    static func setVolume(_ level: Float, of device: AudioDeviceID) -> Bool {
        var address = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
        var value = Float32(min(1, max(0, level)))
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }

    static func isMuted(_ device: AudioDeviceID) -> Bool? {
        number(device, kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput).map { $0 != 0 }
    }

    @discardableResult
    static func setMuted(_ muted: Bool, of device: AudioDeviceID) -> Bool {
        guard isSettable(device, kAudioDevicePropertyMute) else { return false }
        var address = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
        var value: UInt32 = muted ? 1 : 0
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}

// MEDIA-KEY-GATE-BEGIN
/// 음량·음소거 키를 처리할 대상. `system`은 macOS에 그대로 넘기고, `drop`은 출력 전환 중이라 버린다.
enum MediaKeyRoute: Equatable {
    case system, drop
    case group(UInt32)
    case single(String)
}

/// 음량 올림·내림·음소거 키의 누름/뗌. 다른 system 이벤트는 nil.
struct MediaKeyPress: Sendable {
    let key: Int
    let isDown, isRepeat: Bool

    init?(_ event: NSEvent) {
        guard event.type == .systemDefined, event.subtype.rawValue == 8 else { return nil }
        let key = (event.data1 & 0xFFFF_0000) >> 16
        let state = (event.data1 & 0xFF00) >> 8
        guard [0, 1, 7].contains(key), state == 0x0A || state == 0x0B else { return nil }
        self.key = key
        isDown = state == 0x0A
        isRepeat = event.data1 & 1 != 0
    }
}

/// 누름에서 정한 대상을 뗄 때까지 유지한다. 누르는 중 대상이 바뀌면 반복 입력은 어디에도 적용하지 않는다.
struct MediaKeyGate {
    static let volumeUp = 0, volumeDown = 1, mute = 7
    private var held: [Int: MediaKeyRoute] = [:]

    mutating func reset() { held = [:] }

    mutating func handle(key: Int, isDown: Bool, isRepeat: Bool,
                         route: () -> MediaKeyRoute) -> (consume: Bool, apply: MediaKeyRoute?) {
        guard isDown else {
            let was = held.removeValue(forKey: key)
            return (was != nil && was != .system, nil)
        }
        let first = isRepeat ? held[key] : nil
        let current = first == .system ? .system : route()
        let target = first ?? current
        held[key] = target
        guard target != .system else { return (false, nil) }
        // 음소거는 길게 눌러도 한 번만 전환한다.
        let applies = target != .drop && current == target && !(isRepeat && key == Self.mute)
        return (true, applies ? target : nil)
    }
}
// MEDIA-KEY-GATE-END

/// 선택한 출력들에 같은 소리를 보내는 stacked(mirror) 기기를 만들고 정리한다. 앱 시작 때는 항상 꺼져 있다.
@MainActor
final class MultiSpeakerController: ObservableObject {
    static let shared = MultiSpeakerController()

    private static let selectionKey = "multiSpeakerSelectedUIDs"
    /// 비정상 종료 뒤 직접 만든 기기를 찾아 치우기 위한 기록.
    private static let recordKey = "multiSpeakerOwnedDevice"
    private static let preferenceKey = "multiSpeakerDevicePreferences"
    private static let masterKey = "multiSpeakerMasterVolume"
    private static let mixKey = "multiSpeakerSoftwareMix"
    private static let delayReferenceKey = "multiSpeakerDelayReferenceUID"
    /// 늦게 들리는 기준 출력의 UID → 나머지 출력에 더할 지연(ms).
    private static let delayKey = "multiSpeakerDelayMilliseconds"
    private static let videoSyncKey = "multiSpeakerVideoSync"
    private static let videoTrimKey = "multiSpeakerVideoSyncTrim"
    static let maxVideoTrimMilliseconds = 300
    /// 전체·개별·실제 출력 비율의 상한. 1은 원래 출력, 2는 선형 2배이며 1 초과는 정밀 믹싱에서만 낸다.
    static let maxLevel = SpeakerLevel.maximum
    /// 내장 출력의 저장 몫 상한. 전체가 낮아도 지금 실제 음량을 그대로 기억할 수 있어야 한다.
    private static let maxDeviceShare: Float = 100
    /// 음량 변화를 지켜보는 출력.
    private var watchedDevices: Set<AudioDeviceID> = []

    private struct Session {
        let device: AudioDeviceID
        let uid: String
        let previousUID: String?
        let memberUIDs: [String]
        /// 기본 출력이 이 기기로 바뀐 것을 확인했는지.
        var engaged = false
        /// 시작 전 기본 출력의 음량·음소거. 음량은 저장된 전체 음량이 없을 때만 시작값으로 쓴다.
        let startVolume: Float?
        let startMuted: Bool
    }

    /// 음량 속성이 없는 단일 기본 출력(DisplayPort·HDMI 등)을 위한 믹싱. 동시 재생 중에는 없다.
    private struct SingleMix {
        let device: AudioDeviceID
        let uid: String
        var engine: SpeakerMixEngine
        var probe: Timer?
    }

    private static let singleLevelKey = "multiSpeakerSingleLevels"
    /// DDC로 조절하기 시작한 모니터. 이전 소프트웨어 음량은 처음 한 번만 옮긴다.
    private static let monitorKey = "multiSpeakerMonitorUIDs"
    private var singleMix: SingleMix?
    /// 음량 속성은 있지만 쓰기가 실패한 디스플레이 출력.
    private var coreFailed: Set<String> = []
    /// 믹서를 만들지 못한 출력. 장치 알림마다 다시 시도해 반복되지 않게 한다.
    private var failedMixDevice: AudioDeviceID?

    private var session: Session?
    private var listening = false
    private(set) var lastMessage: String? { willSet { objectWillChange.send() } }
    private var engine: SpeakerMixEngine?
    private var probeTimer: Timer?
    private var keyMonitors: [Any] = []
    private var keyTap: CFMachPort?
    private var keyGate = MediaKeyGate()
    private var keyObserver: NSObjectProtocol?
    /// 모니터 DDC 검사가 끝나기 전에 누른 키. 같은 출력에만 이어서 적용한다.
    private var pendingKeys: (uid: String, since: TimeInterval, keys: [Int])?
    private var muted = false
    /// '한 대로 듣기' 선택 횟수. 늦게 도착한 확인이 더 새 선택을 건드리지 않게 한다.
    private var singleOutputRequest = 0
    /// 전체 음소거 상태(동시 재생 중에만 의미가 있다).
    var isMasterMuted: Bool { muted }
    /// 하드웨어 음량·음소거 쓰기가 실패했을 때의 안내.
    private(set) var hardwareWarning: String? { willSet { objectWillChange.send() } }
    /// '한 대만 듣기' 중인 출력. 저장하지 않으며 동시 재생을 끄면 사라진다.
    private(set) var soloUID: String? { willSet { objectWillChange.send() } }
    /// 정밀 믹싱의 현재 상태 설명. 꺼져 있으면 nil.
    private(set) var mixStatus: String? { willSet { objectWillChange.send() } }

    var isActive: Bool { session != nil }

    init() {
        MonitorVolume.shared.onChange = { [weak self] in
            guard let self else { return }
            self.objectWillChange.send()
            self.applyLevels()
            self.syncSingleMix()
            self.flushPendingKeys()
        }
    }

    // MARK: 음량 조절 방법(CoreAudio → 모니터 DDC → 소프트웨어 믹싱)

    func usesCoreVolume(_ device: AudioDeviceID) -> Bool {
        MultiSpeakerHAL.hasVolumeControl(device)
            && (coreFailed.isEmpty || !coreFailed.contains(MultiSpeakerHAL.uid(of: device) ?? ""))
    }

    /// CoreAudio 쓰기가 실패한 디스플레이 출력은 다음부터 DDC나 소프트웨어 믹싱을 쓴다.
    func coreVolumeFailed(_ device: AudioDeviceID) {
        guard MonitorVolume.isDisplayAudio(device), let uid = MultiSpeakerHAL.uid(of: device),
              coreFailed.insert(uid).inserted else { return }
        DispatchQueue.main.async { MonitorVolume.shared.onChange?() }
    }

    private func coreVolume(of device: AudioDeviceID) -> Float? {
        usesCoreVolume(device) ? MultiSpeakerHAL.volume(of: device) : nil
    }

    private func monitorState(_ device: AudioDeviceID, uid: String) -> MonitorVolume.State {
        usesCoreVolume(device) ? .unavailable : MonitorVolume.shared.state(uid: uid, device: device)
    }

    private func isMonitorReady(_ device: AudioDeviceID) -> Bool {
        MultiSpeakerHAL.uid(of: device).map { monitorState(device, uid: $0) == .ready } ?? false
    }

    /// DDC로 조절할 지금의 기본 출력이면 UID.
    private func monitorTarget(_ device: AudioDeviceID) -> String? {
        guard session == nil, pendingUIDs == nil, MultiSpeakerHAL.defaultOutput() == device,
              let uid = MultiSpeakerHAL.uid(of: device), monitorState(device, uid: uid) == .ready else { return nil }
        return uid
    }

    private func isMonitorMuted(_ uid: String) -> Bool {
        singleLevel(uid).muted && MonitorVolume.shared.level(uid: uid) == 0
    }

    private func monitorLevel(_ uid: String) -> Float {
        isMonitorMuted(uid) ? singleLevel(uid).level : MonitorVolume.shared.level(uid: uid)
    }

    private func setMonitor(_ level: Float, muted: Bool, uid: String) {
        saveSingleLevel((level, muted), uid: uid)
        MonitorVolume.shared.set(muted ? 0 : level, uid: uid)
    }

    /// DDC를 처음 쓰는 모니터는, 이전에 소프트웨어로 낮춰 둔 값보다 커지지 않게 한 번만 낮춘다.
    private func adoptMonitor(_ uid: String) {
        var known = UserDefaults.standard.stringArray(forKey: Self.monitorKey) ?? []
        guard !known.contains(uid) else { return }
        known.append(uid)
        UserDefaults.standard.set(known, forKey: Self.monitorKey)
        let stored = singleLevel(uid)
        let current = MonitorVolume.shared.level(uid: uid)
        if softwareMixEnabled, stored.muted || stored.level < min(1, current) {
            setMonitor(min(stored.level, current), muted: stored.muted, uid: uid)
        }
    }

    /// 모니터에 남은 감쇠만큼 뺀 소프트웨어 배율. 증폭하거나 두 번 줄이지 않는다.
    private func compensated(_ gain: Float, uid: String) -> Float {
        min(max(1, gain), gain / MonitorVolume.shared.residual(uid: uid))
    }

    // MARK: 듣기 모드(메뉴와 창이 함께 쓴다)

    enum ListenMode: Int, CaseIterable, Identifiable {
        case single, pick, all

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .single: return "한 대만"
            case .pick: return "골라 듣기"
            case .all: return "모두 듣기"
            }
        }
    }

    private var requestedMode: ListenMode = .single { willSet { objectWillChange.send() } }
    /// 그룹을 다시 만들려고 이전 그룹을 치운 뒤 기다리는 중인 출력 구성.
    private var pendingUIDs: Set<String>? { willSet { objectWillChange.send() } }
    private var switchRequest = 0
    /// 그룹을 다시 만들 때 이어받을 전체 음소거.
    private var carriedMute: Bool?

    /// 출력 구성을 바꾸는 중. 이 동안에는 새 선택을 받지 않는다.
    var isSwitching: Bool { pendingUIDs != nil || session?.engaged == false }

    /// 실제 라우팅과 어긋나는 모드는 보여 주지 않는다.
    var listenMode: ListenMode {
        if isActive || pendingUIDs != nil { return requestedMode }
        if requestedMode == .pick, let output = singleOutputUID,
           selectedUIDs.intersection(connectedUIDs) == [output] { return .pick }
        return .single
    }

    private var connectedUIDs: Set<String> { Set(MultiSpeakerHAL.physicalOutputs().map(\.uid)) }

    /// 목록에서 선택 표시를 할 출력인지.
    func isListening(uid: String) -> Bool {
        if let pendingUIDs { return pendingUIDs.contains(uid) }
        if let session { return session.memberUIDs.contains(uid) }
        return listenMode == .pick ? selectedUIDs.contains(uid) && connectedUIDs.contains(uid) : singleOutputUID == uid
    }

    /// 지금 실제로 소리가 나가는 출력 수와 상태.
    var outputSummary: String {
        if isSwitching { return "출력 전환 중…" }
        if let current = session {
            return isPlaying ? "출력 \(current.memberUIDs.count)대 · 함께 재생 중" : "출력 확인 중…"
        }
        guard let uid = singleOutputUID,
              let output = MultiSpeakerHAL.physicalOutputs().first(where: { $0.uid == uid }) else {
            return "다른 출력 사용 중"
        }
        return "출력 1대 · \(output.name)"
    }

    func setListenMode(_ mode: ListenMode, onFailure: @escaping (String) -> Void) {
        guard !isSwitching, mode != listenMode else { objectWillChange.send(); return }
        lastMessage = nil
        switch mode {
        case .single:
            stop()
            requestedMode = .single
        case .pick:
            applyPick(onFailure: onFailure)
        case .all:
            let outputs = connectedUIDs
            guard outputs.count >= 2 else {
                onFailure("모두 들으려면 출력이 2대 이상 연결되어 있어야 합니다.")
                return
            }
            reconfigure(outputs, mode: .all, onFailure: onFailure)
        }
    }

    /// 목록의 선택 표시를 눌렀을 때. '한 대만'은 기본 출력을 바꾸고, '골라 듣기'는 조합을 바꾼다.
    func chooseOutput(uid: String, name: String, selected: Bool, onFailure: @escaping (String) -> Void) {
        guard !isSwitching else { objectWillChange.send(); return }
        lastMessage = nil
        switch listenMode {
        case .single:
            selectSingleOutput(uid: uid, onFailure: onFailure)
        case .pick:
            if !selected, selectedUIDs.intersection(connectedUIDs) == [uid] {
                onFailure("출력을 한 대 이상 선택해 주세요.")
                return
            }
            setSelected(selected, uid: uid, name: name)
            applyPick(onFailure: onFailure)
        case .all:
            objectWillChange.send()
        }
    }

    /// 기억해 둔 조합을 실제 라우팅에 반영한다. 한 대만 남으면 그 출력을 기본 출력으로 쓴다.
    private func applyPick(onFailure: @escaping (String) -> Void) {
        let outputs = MultiSpeakerHAL.physicalOutputs()
        var picked = selectedUIDs.intersection(outputs.map(\.uid))
        if picked.isEmpty, let uid = singleOutputUID, let output = outputs.first(where: { $0.uid == uid }) {
            setSelected(true, uid: uid, name: output.name)
            picked = [uid]
        }
        if picked.count >= 2 {
            reconfigure(picked, mode: .pick, onFailure: onFailure)
        } else if let only = picked.first {
            selectSingleOutput(uid: only, onFailure: onFailure)
            requestedMode = .pick
        } else {
            onFailure("들을 출력을 선택해 주세요.")
        }
    }

    /// 그룹 구성을 바꾼다. 이전 그룹이 있으면 먼저 치우고 출력이 안정된 뒤 새로 만든다.
    private func reconfigure(_ uids: Set<String>, mode: ListenMode, onFailure: @escaping (String) -> Void) {
        if let current = session, Set(current.memberUIDs) == uids {
            requestedMode = mode
            return
        }
        guard isActive else {
            start(uids: uids, mode: mode, onFailure: onFailure)
            return
        }
        let wasMuted = muted
        stop()
        requestedMode = mode
        pendingUIDs = uids
        let request = switchRequest
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, request == self.switchRequest, self.session == nil else { return }
            self.pendingUIDs = nil
            self.carriedMute = wasMuted
            self.start(uids: uids, mode: mode, onFailure: onFailure)
        }
    }

    // MARK: 창·메뉴의 전체 음량(그룹은 저장된 전체 음량, 한 대는 그 출력의 음량)

    private var singleDevice: AudioDeviceID? {
        guard !isActive, pendingUIDs == nil, let uid = singleOutputUID, connectedUIDs.contains(uid) else { return nil }
        return MultiSpeakerHAL.device(uid: uid)
    }

    /// 지금 조절할 수 없으면 nil.
    var outputVolume: Float? {
        isActive ? groupVolume : singleDevice.flatMap { device in
            coreVolume(of: device) ?? monitorTarget(device).map { monitorLevel($0) } ?? softwareVolume(of: device)
        }
    }

    var isOutputMuted: Bool {
        if isActive { return isPlaying && isMasterMuted }
        guard let device = singleDevice else { return false }
        if !MultiSpeakerHAL.canMute(device) {
            if let uid = monitorTarget(device) { return isMonitorMuted(uid) }
            if let uid = softwareTarget(device) { return singleLevel(uid).muted }
        }
        return MultiSpeakerHAL.isMuted(device) ?? false
    }

    var canMuteOutput: Bool {
        isActive ? groupVolume != nil
            : singleDevice.map {
                MultiSpeakerHAL.canMute($0) || monitorTarget($0) != nil || softwareTarget($0) != nil
            } ?? false
    }

    func setOutputVolume(_ level: Float) {
        if isActive {
            setMasterVolume(adjustedLevel(level), unmute: level > 0)
        } else if let device = singleDevice, monitorTarget(device) != nil || softwareTarget(device) != nil {
            _ = setSoftwareVolume(level, unmute: level > 0)
        } else if let device = singleDevice {
            objectWillChange.send()
            if !MultiSpeakerHAL.setVolume(level, of: device) { coreVolumeFailed(device) }
            if level > 0, MultiSpeakerHAL.isMuted(device) == true { MultiSpeakerHAL.setMuted(false, of: device) }
        }
    }

    func toggleOutputMute() {
        if isActive {
            _ = toggleMute()
        } else if let device = singleDevice, !MultiSpeakerHAL.canMute(device), monitorTarget(device) != nil {
            _ = toggleSoftwareMute()
        } else if let device = singleDevice, !MultiSpeakerHAL.canMute(device), let uid = softwareTarget(device) {
            var stored = singleLevel(uid)
            stored.muted.toggle()
            saveSingleLevel(stored, uid: uid)
            applySingleLevel()
        } else if let device = singleDevice, let current = MultiSpeakerHAL.isMuted(device) {
            objectWillChange.send()
            MultiSpeakerHAL.setMuted(!current, of: device)
        }
    }

    // MARK: 단일 고정 출력

    /// 소프트웨어로 조절할 지금의 기본 출력이면 UID. macOS 음량이나 모니터 DDC를 쓸 수 있으면 nil이며,
    /// DDC 검사 중에도 nil이라 두 방식이 겹쳐 줄이지 않는다.
    private func softwareTarget(_ device: AudioDeviceID) -> String? {
        guard softwareMixEnabled, session == nil, pendingUIDs == nil,
              MultiSpeakerHAL.defaultOutput() == device, !usesCoreVolume(device),
              !(MultiSpeakerHAL.isBluetooth(device) && MultiSpeakerHAL.inputStreamCount(device) > 0),
              let output = MultiSpeakerHAL.physicalOutputs().first(where: { $0.id == device }),
              monitorState(device, uid: output.uid) == .unavailable else { return nil }
        return output.uid
    }

    /// 저장한 적이 없으면 원래 크기(100%)에서 시작해 음량이 갑자기 바뀌지 않는다.
    private func singleLevel(_ uid: String) -> (level: Float, muted: Bool) {
        let stored = UserDefaults.standard.dictionary(forKey: Self.singleLevelKey)?[uid] as? [String: Any] ?? [:]
        return (min(1, max(0, (stored["level"] as? NSNumber)?.floatValue ?? 1)), stored["muted"] as? Bool ?? false)
    }

    private func saveSingleLevel(_ value: (level: Float, muted: Bool), uid: String) {
        objectWillChange.send()
        var all = UserDefaults.standard.dictionary(forKey: Self.singleLevelKey) ?? [:]
        all[uid] = ["level": Double(value.level), "muted": value.muted]
        UserDefaults.standard.set(all, forKey: Self.singleLevelKey)
    }

    private func softwareVolume(of device: AudioDeviceID) -> Float? {
        softwareTarget(device).map { singleLevel($0).level }
    }

    /// 트랙패드용(모니터 DDC·소프트웨어). 소프트웨어 대상이면 신호 확인(원본은 그대로)을 미리 켠다. 대상이 아니면 nil.
    func prepareSoftwareVolume() -> Float? {
        guard let device = MultiSpeakerHAL.defaultOutput() else { return nil }
        if let uid = monitorTarget(device) {
            MonitorVolume.shared.refresh(uid: uid, device: device)
            return monitorLevel(uid)
        }
        guard let uid = softwareTarget(device) else { return nil }
        startSingleMix(device: device, uid: uid)
        return singleMix == nil ? nil : singleLevel(uid).level
    }

    /// 모니터에 보냈거나 실제 소리에 적용됐을 때 true. 신호를 확인하기 전이면 값을 기억했다가 확인되는 즉시 적용한다.
    func setSoftwareVolume(_ level: Float, unmute: Bool) -> Bool {
        guard let device = MultiSpeakerHAL.defaultOutput() else { return false }
        let value = min(1, max(0, level))
        if let uid = monitorTarget(device) {
            if unmute, MultiSpeakerHAL.isMuted(device) == true { MultiSpeakerHAL.setMuted(false, of: device) }
            setMonitor(value, muted: !unmute && isMonitorMuted(uid), uid: uid)
            return true
        }
        guard let uid = softwareTarget(device) else { return false }
        saveSingleLevel((value, unmute ? false : singleLevel(uid).muted), uid: uid)
        if unmute, MultiSpeakerHAL.isMuted(device) == true { MultiSpeakerHAL.setMuted(false, of: device) }
        return applySingleLevel()
    }

    /// 트랙패드용. 지금 적용할 수 없으면 저장값을 뒤집지 않아, 나중에 갑자기 음소거되지 않는다.
    func toggleSoftwareMute() -> (muted: Bool?, changed: Bool) {
        if let device = MultiSpeakerHAL.defaultOutput(), let uid = monitorTarget(device) {
            let muted = !isMonitorMuted(uid)
            setMonitor(monitorLevel(uid), muted: muted, uid: uid)
            return (muted, true)
        }
        guard prepareSoftwareVolume() != nil, let current = singleMix else { return (nil, false) }
        var stored = singleLevel(current.uid)
        guard current.engine.replacesOriginal else { return (stored.muted, false) }
        stored.muted.toggle()
        saveSingleLevel(stored, uid: current.uid)
        return applySingleLevel() ? (stored.muted, true) : (nil, false)
    }

    @discardableResult
    private func applySingleLevel() -> Bool {
        guard let device = MultiSpeakerHAL.defaultOutput(), let uid = softwareTarget(device) else { return false }
        startSingleMix(device: device, uid: uid)
        guard let current = singleMix else { return false }
        guard current.engine.replacesOriginal else {
            hardwareWarning = "아직 적용 전입니다. 소리를 재생하면 적용됩니다. 계속 적용되지 않으면 시스템 오디오 녹음 허용을 확인해 주세요."
            return false
        }
        let stored = singleLevel(uid)
        let gain = stored.muted ? 0
            : compensated(SpeakerLevel(master: stored.level, gain: 1).softwareOnly, uid: uid)
        current.engine.update([uid: (.stereo, gain, 0)])
        hardwareWarning = nil
        return true
    }

    private func makeSingleEngine(uid: String, device: AudioDeviceID, replacesOriginal: Bool) -> SpeakerMixEngine? {
        let member = SpeakerMixEngine.Member(uid: uid,
                                             channels: MultiSpeakerHAL.channelCount(of: device, kAudioDevicePropertyScopeOutput))
        return SpeakerMixEngine(members: [member], replacesOriginal: replacesOriginal, tappedDeviceUID: uid) { [weak self] in
            DispatchQueue.main.async {
                self?.stopSingleMix()
                self?.syncSingleMix()
            }
        }
    }

    /// 원본을 끄지 않는 확인용 엔진으로 시작하고, 신호가 들어오는 것을 본 뒤에만 원본을 대신한다.
    private func startSingleMix(device: AudioDeviceID, uid: String) {
        if let current = singleMix {
            if current.device == device, current.uid == uid { return }
            stopSingleMix()
        }
        startListening()
        guard let engine = makeSingleEngine(uid: uid, device: device, replacesOriginal: false) else {
            failedMixDevice = device
            hardwareWarning = "이 출력의 소프트웨어 음량 조절을 시작하지 못했습니다."
            return
        }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let current = self.singleMix, current.engine.heardSignal else { return }
                current.probe?.invalidate()
                current.engine.stop()
                guard let engine = self.makeSingleEngine(uid: current.uid, device: current.device,
                                                         replacesOriginal: true) else {
                    self.singleMix = nil
                    self.failedMixDevice = current.device
                    self.hardwareWarning = "이 출력의 소프트웨어 음량 조절을 시작하지 못했습니다."
                    return
                }
                self.singleMix = SingleMix(device: current.device, uid: current.uid, engine: engine)
                self.objectWillChange.send()
                self.applySingleLevel()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        singleMix = SingleMix(device: device, uid: uid, engine: engine, probe: timer)
    }

    private func stopSingleMix() {
        guard let current = singleMix else { return }
        current.probe?.invalidate()
        current.engine.stop()
        singleMix = nil
        hardwareWarning = nil
    }

    /// 출력 전환·연결 해제·설정 변경 뒤에 맞춘다. 낮춘 음량이나 음소거가 저장된 출력은 다시 적용한다.
    private func syncSingleMix() {
        let device = MultiSpeakerHAL.defaultOutput()
        // 음량 속성이 없는 디스플레이 출력은 여기서 미리 검사해, 첫 조절 때 기다리지 않게 한다.
        if let device, let uid = monitorTarget(device) { adoptMonitor(uid) }
        let uid = device.flatMap { softwareTarget($0) }
        if let current = singleMix, current.device != device || current.uid != uid { stopSingleMix() }
        if device != failedMixDevice { failedMixDevice = nil }
        guard singleMix == nil, let device, let uid, device != failedMixDevice else { return }
        let stored = singleLevel(uid)
        if stored.muted || stored.level < 1 { applySingleLevel() }
    }

    /// 정밀 믹싱이 원본을 대신해 내보내는 중(좌우 배치가 실제로 적용된 상태).
    var isMixApplied: Bool { engine?.replacesOriginal == true }

    /// 지금 사용자가 새로 올릴 수 있는 상한. 정밀 믹싱을 켜지 않으면 증폭할 방법이 없어 100%까지다.
    var adjustableMaxLevel: Float { softwareMixEnabled ? Self.maxLevel : 1 }

    /// 슬라이더·키 입력을 허용 범위로 맞춘다. 100% 근처는 기준선에 붙인다.
    func adjustedLevel(_ level: Float) -> Float {
        let value = min(adjustableMaxLevel, max(0, level))
        return abs(value - 1) < 0.02 ? 1 : value
    }

    /// 음량 키 한 칸. 100%를 지나칠 때는 한 번 100%에 멈춘다.
    private func steppedMaster(_ step: Float) -> Float {
        let current = masterVolume
        let next = current + step
        return (current < 1 && next > 1) || (current > 1 && next < 1) ? 1 : next
    }

    /// 지금 정밀 믹싱을 끄면 하드웨어 음량이 없는 출력이 원래 크기로 커지는지.
    var turningMixOffRaisesVolume: Bool {
        if let current = singleMix, current.engine.replacesOriginal {
            let stored = singleLevel(current.uid)
            return stored.muted || stored.level < 1
        }
        return isMixApplied && members.contains { coreVolume(of: $0.id) == nil && !isMonitorReady($0.id) }
    }

    /// 실제로 기본 출력이 직접 만든 기기일 때만 '켜짐'이다.
    var isPlaying: Bool {
        guard let current = session, current.engaged else { return false }
        return MultiSpeakerHAL.defaultOutput() == current.device
    }

    var selectedUIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: Self.selectionKey) ?? []) }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue.sorted(), forKey: Self.selectionKey)
        }
    }

    // MARK: 설정(기기 UID 기준)

    struct Preference {
        static let unknownName = "연결되지 않은 출력"
        var name: String
        var gain: Float = 1
        var layout: SpeakerLayout = .stereo
        /// 개별 음소거. `gain`은 그대로 두므로 해제하면 원래 비율로 돌아온다.
        var muted = false
    }

    // MARK: 실제 장치 음량

    /// 비율 대신 실제 장치 음량을 보여 주고 조절하는 출력(macOS 음량이 있는 내장 출력).
    func deviceVolumeTarget(uid: String) -> AudioDeviceID? {
        guard let device = MultiSpeakerHAL.device(uid: uid), MultiSpeakerHAL.isBuiltIn(device),
              coreVolume(of: device) != nil else { return nil }
        return device
    }

    /// 지금 읽히는 실제 음량. macOS 음량도 모니터 DDC도 없는 출력은 nil.
    func actualVolume(uid: String) -> Float? {
        guard let device = MultiSpeakerHAL.device(uid: uid) else { return nil }
        if let volume = coreVolume(of: device) { return volume }
        return monitorState(device, uid: uid) == .ready ? MonitorVolume.shared.level(uid: uid) : nil
    }

    /// 상대 비율을 쓰는 출력의 표시. 함께 재생 중일 때만 실제 음량을 덧붙인다.
    func shareText(uid: String) -> String {
        let share = "비율 \(Int((preference(for: uid).gain * 100).rounded()))%"
        guard isPlaying, isListening(uid: uid), let volume = actualVolume(uid: uid) else { return share }
        return "\(share) · 음량 \(Int((volume * 100).rounded()))%"
    }

    func setDeviceVolume(_ level: Float, uid: String) {
        guard let device = deviceVolumeTarget(uid: uid) else { return }
        objectWillChange.send()
        let value = min(1, max(0, level))
        guard MultiSpeakerHAL.setVolume(value, of: device) else {
            hardwareWarning = "내장 스피커 음량을 바꾸지 못했습니다."
            return
        }
        adoptDeviceVolume(value, uid: uid)
    }

    /// 함께 재생 중에 정한 내장 음량을 그룹 안의 몫으로 기억해, 다음 조작이 이전 값으로 되돌리지 않게 한다.
    private func adoptDeviceVolume(_ volume: Float, uid: String) {
        let common = min(1, masterVolume)
        guard isPlaying, session?.memberUIDs.contains(uid) == true, common >= 0.01 else { return }
        var updated = preference(for: uid)
        guard abs(min(1, common * updated.gain) - volume) > 0.005 else { return } // 한툴이 방금 쓴 값
        updated.gain = volume / common
        if updated.name == Preference.unknownName, let device = MultiSpeakerHAL.device(uid: uid) {
            updated.name = MultiSpeakerHAL.name(of: device)
        }
        savePreference(updated, for: uid)
    }

    /// 음량 키·사운드 설정 등 한툴 밖에서 바꾼 장치 음량을 화면에 반영한다.
    private func watchVolumes() {
        let outputs = MultiSpeakerHAL.physicalOutputs()
        watchedDevices.formIntersection(outputs.map(\.id))
        for output in outputs where !watchedDevices.contains(output.id) {
            var address = MultiSpeakerHAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                                  kAudioDevicePropertyScopeOutput)
            guard AudioObjectHasProperty(output.id, &address) else { continue }
            let uid = output.uid
            let status = AudioObjectAddPropertyListenerBlock(output.id, &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.deviceVolumeChanged(uid: uid) }
            }
            if status == noErr { watchedDevices.insert(output.id) }
        }
    }

    private func deviceVolumeChanged(uid: String) {
        objectWillChange.send()
        if let device = deviceVolumeTarget(uid: uid), let volume = coreVolume(of: device) {
            adoptDeviceVolume(volume, uid: uid)
        }
    }

    func preference(for uid: String) -> Preference {
        let stored = (UserDefaults.standard.dictionary(forKey: Self.preferenceKey)?[uid] as? [String: Any]) ?? [:]
        let limit = deviceVolumeTarget(uid: uid) == nil ? Self.maxLevel : Self.maxDeviceShare
        return Preference(name: stored["name"] as? String ?? Preference.unknownName,
                          gain: min(limit, max(0, (stored["gain"] as? NSNumber)?.floatValue ?? 1)),
                          layout: (stored["layout"] as? String).flatMap(SpeakerLayout.init) ?? .stereo,
                          muted: stored["muted"] as? Bool ?? false)
    }

    func setPreference(_ preference: Preference, for uid: String) {
        savePreference(preference, for: uid)
        applyLevels()
    }

    private func savePreference(_ preference: Preference, for uid: String) {
        objectWillChange.send()
        var all = UserDefaults.standard.dictionary(forKey: Self.preferenceKey) ?? [:]
        all[uid] = ["name": preference.name, "gain": Double(preference.gain), "layout": preference.layout.rawValue,
                    "muted": preference.muted]
        UserDefaults.standard.set(all, forKey: Self.preferenceKey)
    }

    func setSelected(_ selected: Bool, uid: String, name: String) {
        var selection = selectedUIDs
        if selected { selection.insert(uid) } else { selection.remove(uid) }
        selectedUIDs = selection
        var updated = preference(for: uid)
        updated.name = name
        setPreference(updated, for: uid)
    }

    /// 사용자가 직접 켠 경우에만 시스템 소리 접근(process tap)을 쓴다.
    var softwareMixEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.mixKey) }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: Self.mixKey)
            updateMixing()
        }
    }

    // MARK: 지연 보정

    /// 늦게 들리는 기준 출력. 이 출력은 그대로 두고 나머지를 늦춘다. 지정하지 않으면 nil.
    var delayReferenceUID: String? {
        get { UserDefaults.standard.string(forKey: Self.delayReferenceKey) }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: Self.delayReferenceKey)
            applyLevels(writesHardware: false)
        }
    }

    func delayMilliseconds(for uid: String) -> Int {
        let stored = (UserDefaults.standard.dictionary(forKey: Self.delayKey)?[uid] as? NSNumber)?.intValue ?? 0
        return min(SpeakerMixEngine.maxDelayMilliseconds, max(0, stored))
    }

    func setDelayMilliseconds(_ milliseconds: Int, for uid: String) {
        objectWillChange.send()
        var all = UserDefaults.standard.dictionary(forKey: Self.delayKey) ?? [:]
        all[uid] = min(SpeakerMixEngine.maxDelayMilliseconds, max(0, milliseconds))
        UserDefaults.standard.set(all, forKey: Self.delayKey)
        applyLevels(writesHardware: false)
    }

    /// 지금 재생 중인 그룹에 기준 출력이 들어 있는지.
    var isDelayReferencePlaying: Bool {
        guard isPlaying, let reference = delayReferenceUID else { return false }
        return session?.memberUIDs.contains(reference) == true
    }

    // MARK: 영상 화면 맞추기(한툴 브라우저·브라우저 확장)

    var videoSyncEnabled: Bool {
        // 저장값이 없으면 자동(켜짐). 사용자가 직접 끈 값은 그대로 따른다.
        get { UserDefaults.standard.object(forKey: Self.videoSyncKey) as? Bool ?? true }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: Self.videoSyncKey)
            publishVideoSync()
        }
    }

    /// 적용 중인 스피커 지연에 더하는 화면 전용 미세조절. 스피커 지연 저장값은 바꾸지 않는다.
    var videoSyncTrimMilliseconds: Int {
        get {
            let limit = Self.maxVideoTrimMilliseconds
            return min(limit, max(-limit, UserDefaults.standard.integer(forKey: Self.videoTrimKey)))
        }
        set {
            objectWillChange.send()
            let limit = Self.maxVideoTrimMilliseconds
            UserDefaults.standard.set(min(limit, max(-limit, newValue)), forKey: Self.videoTrimKey)
            publishVideoSync()
        }
    }

    /// 지금 브라우저에 알리는 화면 지연(ms). 스피커 지연이 실제 소리에 적용 중일 때만 0보다 크다.
    var videoDelayMilliseconds: Int {
        guard videoSyncEnabled, isMixApplied, isDelayReferencePlaying, let reference = delayReferenceUID else { return 0 }
        let applied = delayMilliseconds(for: reference)
        guard applied > 0 else { return 0 }
        return min(BrowserVideoSync.maxDelayMilliseconds, max(0, applied + videoSyncTrimMilliseconds))
    }

    private func publishVideoSync() {
        let delay = videoDelayMilliseconds
        BrowserVideoSync.shared.delayMilliseconds = delay
        PageVideoSync.shared.delayMilliseconds = delay
    }

    // MARK: 개별 음소거·단독 듣기

    /// 지금 이 출력의 소리를 실제로 끌 수 있는지. 하드웨어 음량·음소거가 없으면 정밀 믹싱이 적용되어야 한다.
    func canSilence(uid: String) -> Bool {
        guard let device = MultiSpeakerHAL.device(uid: uid) else { return false }
        return isMixApplied || MultiSpeakerHAL.canMute(device) || coreVolume(of: device) != nil
            || isMonitorReady(device)
    }

    /// 나머지 출력을 모두 끌 수 있을 때만 한 대만 들을 수 있다.
    func canSolo(uid: String) -> Bool {
        guard isPlaying, let current = session, current.memberUIDs.contains(uid) else { return false }
        return current.memberUIDs.allSatisfy { $0 == uid || canSilence(uid: $0) }
    }

    /// 같은 출력을 다시 누르면 전체로 복귀한다. 저장된 음량·음소거는 바꾸지 않는다.
    func toggleSolo(uid: String) {
        if soloUID == uid {
            soloUID = nil
        } else if canSolo(uid: uid) {
            soloUID = uid
        } else {
            return
        }
        applyLevels()
    }

    // MARK: 전체 음량

    var masterVolume: Float {
        min(Self.maxLevel, max(0, (UserDefaults.standard.object(forKey: Self.masterKey) as? NSNumber)?.floatValue ?? 0.5))
    }

    private var members: [(id: AudioDeviceID, uid: String)] {
        (session?.memberUIDs ?? []).compactMap { uid in MultiSpeakerHAL.device(uid: uid).map { ($0, uid) } }
    }

    /// 조절할 수 있는 출력이 하나도 없으면 nil.
    var groupVolume: Float? {
        guard isPlaying else { return nil }
        let controllable = engine?.replacesOriginal == true
            || members.contains { coreVolume(of: $0.id) != nil || isMonitorReady($0.id) }
        return controllable ? masterVolume : nil
    }

    @discardableResult
    func setMasterVolume(_ level: Float, unmute: Bool) -> Bool {
        objectWillChange.send()
        UserDefaults.standard.set(Double(min(adjustableMaxLevel, max(0, level))), forKey: Self.masterKey)
        if unmute { muted = false }
        guard isPlaying else { return false }
        applyLevels()
        return groupVolume != nil
    }

    func toggleMute() -> (muted: Bool?, changed: Bool) {
        guard isPlaying else { return (nil, false) }
        let affects = engine?.replacesOriginal == true
            || members.contains {
                MultiSpeakerHAL.canMute($0.id) || coreVolume(of: $0.id) != nil || isMonitorReady($0.id)
            }
        guard affects else { return (nil, false) }
        objectWillChange.send()
        muted.toggle()
        applyLevels()
        return (muted, true)
    }

    /// 전체 음량과 스피커별 비율을 실제 출력에 반영한다(`SpeakerLevel`). 하드웨어 음량이 없는 출력은 정밀 믹싱에서만 조절된다.
    /// 지연만 바뀐 경우에는 `writesHardware`를 꺼서, 슬라이더를 움직이는 동안 무선 출력에 음량 명령이 쏟아지지 않게 한다.
    private func applyLevels(writesHardware: Bool = true) {
        guard session?.engaged == true else { return }
        var software: [String: (layout: SpeakerLayout, gain: Float, delayMilliseconds: Int)] = [:]
        // 기준 출력이 그룹에 없으면 지연을 적용하지 않는다.
        let reference = delayReferenceUID.flatMap { session?.memberUIDs.contains($0) == true ? $0 : nil }
        let referenceDelay = reference.map { delayMilliseconds(for: $0) } ?? 0
        var writeFailed = false
        for member in members {
            let preference = preference(for: member.uid)
            let level = SpeakerLevel(master: masterVolume, gain: preference.gain,
                                     ownLimit: deviceVolumeTarget(uid: member.uid) == nil ? Self.maxLevel : 1)
            let silenced = muted || preference.muted || (soloUID != nil && soloUID != member.uid)
            let canMute = MultiSpeakerHAL.canMute(member.id)
            let delay = member.uid == reference ? 0 : referenceDelay
            if usesCoreVolume(member.id), MultiSpeakerHAL.volume(of: member.id) != nil {
                // 음소거를 지원하지 않는 출력만 음량 0으로 끈다. 해제하면 저장된 비율로 다시 계산한다.
                if writesHardware {
                    // 하드웨어에는 1을 넘겨 쓰지 않고, 전체 100% 초과분도 반영하지 않는다(정밀 믹싱의 공통 배율).
                    if !MultiSpeakerHAL.setVolume(silenced && !canMute ? 0 : level.hardware, of: member.id) {
                        writeFailed = true
                        coreVolumeFailed(member.id)
                    }
                    if canMute, !MultiSpeakerHAL.setMuted(silenced, of: member.id) { writeFailed = true }
                }
                software[member.uid] = (preference.layout, silenced ? 0 : level.boost, delay)
            } else {
                if writesHardware, canMute, !MultiSpeakerHAL.setMuted(silenced, of: member.id) { writeFailed = true }
                if monitorState(member.id, uid: member.uid) == .ready {
                    if writesHardware {
                        recordMonitorLevel(uid: member.uid)
                        MonitorVolume.shared.set(silenced && !canMute ? 0 : level.hardware, uid: member.uid)
                    }
                    software[member.uid] = (preference.layout, silenced ? 0 : level.boost, delay)
                } else {
                    let gain = silenced ? 0 : compensated(level.softwareOnly, uid: member.uid)
                    software[member.uid] = (preference.layout, gain, delay)
                }
            }
        }
        engine?.update(software)
        if writesHardware {
            let warning = writeFailed ? "일부 출력의 음량·음소거를 바꾸지 못했습니다. 사운드 설정에서 확인해 주세요." : nil
            if warning != hardwareWarning { hardwareWarning = warning }
        }
        publishVideoSync()
    }

    private func originalLevels(of members: [(id: AudioDeviceID, uid: String, name: String)]) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        for member in members {
            var levels: [String: Any] = [:]
            if let volume = MultiSpeakerHAL.volume(of: member.id) { levels["volume"] = Double(volume) }
            if MultiSpeakerHAL.canMute(member.id), let muted = MultiSpeakerHAL.isMuted(member.id) { levels["muted"] = muted }
            result[member.uid] = levels
        }
        return result
    }

    private func restoreLevels(_ levels: [String: [String: Any]]) {
        for (uid, original) in levels {
            if let monitor = original["monitor"] as? NSNumber {
                MonitorVolume.shared.restore(monitor.intValue, uid: uid)
            }
            guard let device = MultiSpeakerHAL.device(uid: uid) else { continue }
            if let volume = original["volume"] as? NSNumber { MultiSpeakerHAL.setVolume(volume.floatValue, of: device) }
            if let muted = original["muted"] as? Bool { MultiSpeakerHAL.setMuted(muted, of: device) }
        }
    }

    private var recordedLevels: [String: [String: Any]] {
        UserDefaults.standard.dictionary(forKey: Self.recordKey)?["levels"] as? [String: [String: Any]] ?? [:]
    }

    /// 모니터 음량은 검사가 끝난 뒤에야 알 수 있어, 처음 바꾸기 직전에 원래 값을 복구 기록에 더한다.
    private func recordMonitorLevel(uid: String) {
        guard var record = UserDefaults.standard.dictionary(forKey: Self.recordKey),
              var levels = record["levels"] as? [String: [String: Any]], levels[uid]?["monitor"] == nil,
              let value = MonitorVolume.shared.raw(uid: uid) else { return }
        levels[uid, default: [:]]["monitor"] = value
        record["levels"] = levels
        UserDefaults.standard.set(record, forKey: Self.recordKey)
    }

    // MARK: 정밀 믹싱

    private func updateMixing() {
        // 믹싱 상태가 바뀌면 끌 수 있는 출력도 달라지므로 단독 듣기를 해제한다.
        soloUID = nil
        stopMixing()
        syncSingleMix()
        guard softwareMixEnabled, session?.engaged == true else { applyLevels(); return }
        let members = self.members
        // 마이크 스트림은 끄고 쓰지만, 블루투스 헤드셋은 묶는 것만으로 통화 음질로 바뀔 수 있어 제외한다.
        guard !members.contains(where: { MultiSpeakerHAL.isBluetooth($0.id) && MultiSpeakerHAL.inputStreamCount($0.id) > 0 }) else {
            mixStatus = "마이크가 함께 있는 블루투스 출력은 정밀 믹싱을 지원하지 않아 기본 동시 재생으로 재생합니다. 지연 보정도 적용되지 않습니다."
            applyLevels()
            return
        }
        applyLevels()
        // 먼저 원본을 끄지 않고 소리를 받을 수 있는지 확인한다. 거절된 상태면 무음만 들어와 기본 재생이 유지된다.
        guard startEngine(replacesOriginal: false) else { return }
        mixStatus = "정밀 믹싱 대기 중 · 소리를 재생하면 적용됩니다. 적용되지 않으면 시스템 설정 > 개인정보 보호 및 보안에서 시스템 오디오 녹음 허용을 확인해 주세요."
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.engine?.heardSignal == true else { return }
                self.probeTimer?.invalidate()
                self.probeTimer = nil
                self.engine?.stop()
                self.engine = nil
                guard self.startEngine(replacesOriginal: true) else { return }
                self.mixStatus = "정밀 믹싱 적용 중 · 좌우 배치·음량·지연 보정이 반영됩니다."
                self.applyLevels()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        probeTimer = timer
    }

    private func startEngine(replacesOriginal: Bool) -> Bool {
        let list = members.map {
            SpeakerMixEngine.Member(uid: $0.uid,
                                    channels: MultiSpeakerHAL.channelCount(of: $0.id, kAudioDevicePropertyScopeOutput))
        }
        engine = SpeakerMixEngine(members: list, replacesOriginal: replacesOriginal) { [weak self] in
            // 엔진의 리스너 안에서 그 엔진을 없애지 않도록 다음 차례에 다시 만든다.
            DispatchQueue.main.async { self?.updateMixing() }
        }
        if engine == nil { mixStatus = "정밀 믹싱을 시작하지 못해 기본 동시 재생으로 재생합니다. 지연 보정도 적용되지 않습니다." }
        return engine != nil
    }

    private func stopMixing() {
        probeTimer?.invalidate()
        probeTimer = nil
        engine?.stop()
        engine = nil
        mixStatus = nil
        publishVideoSync()
    }

    /// 지금 조절 대상에 든 내장 스피커의 실제 음량. 함께 재생 중이면 듣는 내장 출력, 아니면 기본 출력이 내장일 때.
    func builtInOutputState() -> (level: Float, muted: Bool)? {
        let device: AudioDeviceID?
        var silenced = false
        if isPlaying {
            let member = members.first { isListening(uid: $0.uid) && deviceVolumeTarget(uid: $0.uid) != nil }
            device = member?.id
            if let uid = member?.uid {
                silenced = muted || preference(for: uid).muted || (soloUID != nil && soloUID != uid)
            }
        } else {
            device = MultiSpeakerHAL.defaultOutput().flatMap { MultiSpeakerHAL.isBuiltIn($0) ? $0 : nil }
        }
        guard let device, let level = coreVolume(of: device) else { return nil }
        return (level, silenced || MultiSpeakerHAL.isMuted(device) == true)
    }

    // MARK: 키보드 음량 키

    /// 동시 재생 기기와 음량 속성이 없는 단일 출력은 macOS가 음량 키를 처리하지 못해 한툴이 처리한다.
    /// 손쉬운 사용 권한이 이미 있으면 처리한 키를 소비하는 탭을, 없으면 지켜보기만 하는 감시를 쓴다(권한은 요청하지 않는다).
    func startMediaKeys() {
        if keyObserver == nil {
            keyObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.startMediaKeys() }
            }
        }
        guard keyTap == nil else { return }
        if installKeyTap() {
            keyMonitors.forEach { NSEvent.removeMonitor($0) }
            keyMonitors = []
            return
        }
        guard keyMonitors.isEmpty else { return }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: .systemDefined, handler: { [weak self] event in
            guard let press = MediaKeyPress(event) else { return }
            MainActor.assumeIsolated { _ = self?.handleMediaKey(press, consuming: false) }
        }) {
            keyMonitors.append(monitor)
        }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: .systemDefined, handler: { [weak self] event in
            guard let press = MediaKeyPress(event) else { return event }
            let consumed = MainActor.assumeIsolated { self?.handleMediaKey(press, consuming: true) ?? false }
            return consumed ? nil : event
        }) {
            keyMonitors.append(monitor)
        }
    }

    private func installKeyTap() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<MultiSpeakerController>.fromOpaque(info).takeUnretainedValue()
            let press = type.rawValue == 14 ? NSEvent(cgEvent: event).flatMap(MediaKeyPress.init) : nil
            let consumed = MainActor.assumeIsolated { owner.handleTapped(type, press) }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }
        // 14 = NX_SYSDEFINED. 일반 키 입력은 받지 않는다. 공유 인스턴스라 참조를 따로 잡지 않는다.
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: CGEventMask(1) << 14, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        keyTap = tap
        return true
    }

    private func handleTapped(_ type: CGEventType, _ press: MediaKeyPress?) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            keyGate.reset()
            if let keyTap { CGEvent.tapEnable(tap: keyTap, enable: true) }
            return false
        }
        return press.map { handleMediaKey($0, consuming: true) } ?? false
    }

    /// true면 한툴이 처리한 키다. 음량·음소거 키 말고는 읽지 않으며 기록하지 않는다.
    private func handleMediaKey(_ press: MediaKeyPress, consuming: Bool) -> Bool {
        let key = press.key
        let result = keyGate.handle(key: key, isDown: press.isDown, isRepeat: press.isRepeat,
                                    route: { self.mediaKeyRoute() })
        if let route = result.apply {
            // 소비할 수 없을 때, 음소거를 지원하는 단일 출력은 macOS가 전환할 수 있어 겹쳐 뒤집지 않는다.
            let systemMutes = !consuming && key == MediaKeyGate.mute && route != .drop
                && !isActive && MultiSpeakerHAL.defaultOutput().map(MultiSpeakerHAL.canMute) == true
            // 탭 응답이 늦어지지 않게 다음 차례에 적용한다.
            if !systemMutes { DispatchQueue.main.async { [weak self] in self?.applyMediaKey(key, to: route) } }
        }
        return result.consume
    }

    private func mediaKeyRoute() -> MediaKeyRoute {
        if isSwitching { return .drop }
        if let session { return isPlaying ? .group(session.device) : .system }
        guard let device = MultiSpeakerHAL.defaultOutput(), let uid = MultiSpeakerHAL.uid(of: device),
              MultiSpeakerHAL.ownedMembers(of: device) == nil, !usesCoreVolume(device) else { return .system }
        if monitorState(device, uid: uid) != .unavailable { return .single(uid) }
        return softwareTarget(device) != nil ? .single(uid) : .system
    }

    private func applyMediaKey(_ key: Int, to route: MediaKeyRoute) {
        // 그사이 출력이 바뀌었으면 버린다.
        guard mediaKeyRoute() == route else { return }
        switch route {
        case .system, .drop:
            return
        case .group:
            switch key {
            case MediaKeyGate.volumeUp: setMasterVolume(steppedMaster(1 / 16), unmute: true)
            case MediaKeyGate.volumeDown: setMasterVolume(steppedMaster(-1 / 16), unmute: false)
            default: _ = toggleMute()
            }
            // 한툴이 키를 소비해 macOS 표시가 없으므로 직접 보인다.
            TrackpadEdgeHUD.showBuiltInVolume()
        case .single(let uid):
            guard let device = MultiSpeakerHAL.defaultOutput() else { return }
            if monitorState(device, uid: uid) == .probing {
                let now = ProcessInfo.processInfo.systemUptime
                if pendingKeys?.uid != uid { pendingKeys = (uid, now, []) }
                pendingKeys?.since = now
                pendingKeys?.keys.append(key)
            } else {
                applySingleKey(key, uid: uid, device: device)
            }
        }
    }

    private func applySingleKey(_ key: Int, uid: String, device: AudioDeviceID) {
        if key != MediaKeyGate.mute {
            let current = monitorTarget(device) != nil ? monitorLevel(uid) : singleLevel(uid).level
            let up = key == MediaKeyGate.volumeUp
            _ = setSoftwareVolume(current + (up ? 1 / 16 : -1 / 16), unmute: up)
        } else if MultiSpeakerHAL.canMute(device) {
            objectWillChange.send()
            MultiSpeakerHAL.setMuted(MultiSpeakerHAL.isMuted(device) != true, of: device)
        } else if monitorTarget(device) != nil {
            _ = toggleSoftwareMute()
        } else {
            // 믹서가 신호를 확인하기 전이어도 누른 음소거는 저장해 확인 즉시 적용한다.
            var stored = singleLevel(uid)
            stored.muted.toggle()
            saveSingleLevel(stored, uid: uid)
            applySingleLevel()
        }
    }

    private func flushPendingKeys() {
        guard let pending = pendingKeys else { return }
        guard mediaKeyRoute() == .single(pending.uid), ProcessInfo.processInfo.systemUptime - pending.since < 8,
              let device = MultiSpeakerHAL.defaultOutput() else {
            pendingKeys = nil
            return
        }
        guard monitorState(device, uid: pending.uid) != .probing else { return }
        pendingKeys = nil
        pending.keys.forEach { applySingleKey($0, uid: pending.uid, device: device) }
    }

    private func markEngaged() {
        guard let current = session, !current.engaged else { return }
        objectWillChange.send()
        session?.engaged = true
        muted = carriedMute ?? current.startMuted
        carriedMute = nil
        // 저장된 전체 음량은 그대로 둔다. 한 번도 정하지 않았을 때만 시작 전 출력의 음량을 쓴다.
        if UserDefaults.standard.object(forKey: Self.masterKey) == nil, let volume = current.startVolume {
            UserDefaults.standard.set(Double(volume), forKey: Self.masterKey)
        }
        startMediaKeys()
        updateMixing()
    }

    // MARK: 시작·해제

    func report(_ message: String) { lastMessage = message }

    /// `uids`가 없으면 기억해 둔 '골라 듣기' 조합으로 켠다. '모두 듣기'는 조합을 덮어쓰지 않는다.
    func start(uids: Set<String>? = nil, mode: ListenMode = .pick, onFailure: @escaping (String) -> Void) {
        guard session == nil, pendingUIDs == nil else { return }
        recoverLeftover() // 지난번에 치우지 못한 기기의 기록을 덮어쓰기 전에 다시 정리한다.
        lastMessage = nil
        let selected = uids ?? selectedUIDs
        let members = MultiSpeakerHAL.physicalOutputs().filter { selected.contains($0.uid) }
        guard members.count >= 2 else {
            onFailure("연결된 출력을 2개 이상 선택해 주세요.")
            return
        }
        stopSingleMix() // 같은 소리를 두 믹서가 내보내지 않게 먼저 정리한다.
        // 시계 기준은 내장 출력을 우선하고, 나머지는 드리프트 보정을 켠다.
        let main = members.first { MultiSpeakerHAL.isBuiltIn($0.id) } ?? members[0]
        let ordered = [main] + members.filter { $0.uid != main.uid }
        let uid = MultiSpeakerHAL.uidPrefix + UUID().uuidString
        let previous = MultiSpeakerHAL.defaultOutput()
        let previousUID = previous.flatMap { MultiSpeakerHAL.uid(of: $0) }
        let startVolume = previous.flatMap { MultiSpeakerHAL.volume(of: $0) }
        let startMuted = previous.flatMap { MultiSpeakerHAL.isMuted($0) } ?? false
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "한툴 스피커 동시 재생",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: 0, // 비공개 기기는 시스템 전체 출력으로 쓸 수 없다.
            kAudioAggregateDeviceIsStackedKey: 1,
            kAudioAggregateDeviceMainSubDeviceKey: main.uid,
            kAudioAggregateDeviceSubDeviceListKey: ordered.map { member -> [String: Any] in
                [kAudioSubDeviceUIDKey: member.uid,
                 kAudioSubDeviceDriftCompensationKey: member.uid == main.uid ? 0 : 1]
            }
        ]
        saveRecord(uid: uid, previousUID: previousUID, levels: originalLevels(of: members))
        var device = AudioDeviceID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
        guard status == noErr, device != kAudioObjectUnknown else {
            UserDefaults.standard.removeObject(forKey: Self.recordKey)
            syncSingleMix()
            onFailure("동시 재생 기기를 만들지 못했습니다. (오류 \(status))")
            return
        }
        objectWillChange.send()
        session = Session(device: device, uid: uid, previousUID: previousUID, memberUIDs: ordered.map(\.uid),
                          startVolume: startVolume, startMuted: startMuted)
        requestedMode = mode
        startListening()
        engage(uid: uid, attempt: 0, onFailure: onFailure)
    }

    /// 새 기기는 바로 준비되지 않을 수 있어 잠시 기다리며 기본 출력으로 바꾼다.
    private func engage(uid: String, attempt: Int, onFailure: @escaping (String) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, let current = self.session, current.uid == uid, !current.engaged else { return }
            if MultiSpeakerHAL.defaultOutput() == current.device {
                self.markEngaged()
                return
            }
            guard attempt < 15 else {
                self.stop()
                let detail = self.lastMessage.map { "\n\($0)" } ?? ""
                onFailure("선택한 출력으로 동시 재생을 시작하지 못해 껐습니다." + detail)
                return
            }
            if MultiSpeakerHAL.isAlive(current.device), MultiSpeakerHAL.isStacked(current.device) {
                _ = MultiSpeakerHAL.setDefaultOutput(current.device)
            }
            self.engage(uid: uid, attempt: attempt + 1, onFailure: onFailure)
        }
    }

    /// 직접 만든 기기를 치운다. 기본 출력이 아직 그 기기일 때만 원래 출력으로 되돌린다.
    /// `preferredUID`는 사용자가 방금 '한 대로 듣기'에서 고른 출력으로, 있으면 원래 출력보다 먼저 쓴다.
    /// 원래 출력은 켤 때마다 다시 기록하므로, 그전에 사용자가 고른 출력(메뉴·시스템 설정)이 그대로 따라온다.
    func stop(preferredUID: String? = nil) {
        // 기다리던 구성 변경은 취소한다.
        switchRequest += 1
        carriedMute = nil
        pendingUIDs = nil
        requestedMode = .single
        guard let current = session else { return }
        // 그룹이 사라지면 테스트 음악이 다른 출력에서 이어지지 않게 음량 복원 전에 먼저 멈춘다.
        SpeakerTestPlayer.shared.groupWillStop()
        // 원본 음소거는 출력을 되돌린 뒤에 푼다. 먼저 풀면 소프트웨어 음량을 쓰던 출력이 잠깐 원래 크기로 커진다.
        probeTimer?.invalidate()
        probeTimer = nil
        objectWillChange.send()
        session = nil
        soloUID = nil
        publishVideoSync() // 출력을 되돌리기 전에 화면부터 원본으로 복구한다.
        // 원래 음량을 복원하는 동안 믹싱 출력이 커지지 않게 먼저 무음으로 만든다.
        engine?.silence()
        let levels = recordedLevels
        remove(device: current.device, uid: current.uid,
               fallbackUIDs: [preferredUID, current.previousUID].compactMap { $0 } + current.memberUIDs)
        restoreLevels(levels)
        stopMixing()
        hardwareWarning = nil
        // 그룹을 다시 만드는 중이면 `pendingUIDs`가 먼저 설정되어 건너뛴다.
        DispatchQueue.main.async { [weak self] in self?.syncSingleMix() }
    }

    private func remove(device: AudioDeviceID, uid: String, fallbackUIDs: [String]) {
        guard uid.hasPrefix(MultiSpeakerHAL.uidPrefix), MultiSpeakerHAL.uid(of: device) == uid else {
            UserDefaults.standard.removeObject(forKey: Self.recordKey)
            return
        }
        var restored: AudioDeviceID?
        if MultiSpeakerHAL.defaultOutput() == device {
            let outputs = MultiSpeakerHAL.physicalOutputs()
            let target = fallbackUIDs.lazy.compactMap { MultiSpeakerHAL.device(uid: $0) }
                .first { MultiSpeakerHAL.isAlive($0) } ?? outputs.first?.id
            if let target, MultiSpeakerHAL.setDefaultOutput(target) { restored = target }
        }
        var restoreFailed = MultiSpeakerHAL.defaultOutput() == device && restored == nil
        let status = AudioHardwareDestroyAggregateDevice(device)
        // 제거하면서 macOS가 다른 출력을 고른 경우를 바로잡는다.
        if let restored, MultiSpeakerHAL.defaultOutput() != restored {
            restoreFailed = !MultiSpeakerHAL.setDefaultOutput(restored)
        }
        if status == noErr {
            UserDefaults.standard.removeObject(forKey: Self.recordKey)
        } else {
            lastMessage = "동시 재생 기기를 정리하지 못했습니다. 다음 실행 때 다시 시도합니다."
        }
        if restoreFailed {
            lastMessage = "원래 출력으로 되돌리지 못했습니다. 사운드 설정에서 확인해 주세요."
        }
    }

    // MARK: 비정상 종료 복구

    private func saveRecord(uid: String, previousUID: String?, levels: [String: [String: Any]]) {
        var record: [String: Any] = ["uid": uid, "pid": Int(ProcessInfo.processInfo.processIdentifier),
                                     "levels": levels]
        record["previousUID"] = previousUID
        UserDefaults.standard.set(record, forKey: Self.recordKey)
    }

    func recoverLeftover() {
        // 앱 시작 때도 저장한 단일 고정 출력의 음량을 이어서 적용한다.
        DispatchQueue.main.async { [weak self] in
            self?.startListening()
            MonitorVolume.shared.resumeRestores()
            self?.syncSingleMix()
        }
        guard session == nil,
              let record = UserDefaults.standard.dictionary(forKey: Self.recordKey),
              let uid = record["uid"] as? String else { return }
        // 같은 설정을 쓰는 다른 한툴이 실행 중이면 그쪽 기기는 건드리지 않는다.
        if let pid = record["pid"] as? Int, pid != Int(ProcessInfo.processInfo.processIdentifier),
           NSRunningApplication(processIdentifier: pid_t(pid))?.bundleIdentifier == Bundle.main.bundleIdentifier {
            return
        }
        let levels = recordedLevels
        guard let device = MultiSpeakerHAL.device(uid: uid) else {
            UserDefaults.standard.removeObject(forKey: Self.recordKey)
            restoreLevels(levels)
            return
        }
        remove(device: device, uid: uid, fallbackUIDs: [record["previousUID"] as? String].compactMap { $0 })
        restoreLevels(levels)
    }

    // MARK: 변화 감시

    /// 설정 화면도 연결 변화를 따라가도록 호출한다.
    func startListening() {
        guard !listening else { return }
        listening = true
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var address = MultiSpeakerHAL.address(selector)
            AudioObjectAddPropertyListenerBlock(MultiSpeakerHAL.system, &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.hardwareChanged() }
            }
        }
        watchVolumes()
    }

    private func hardwareChanged() {
        watchVolumes()
        objectWillChange.send()
        let connected = Set(MultiSpeakerHAL.physicalOutputs().map(\.uid))
        MonitorVolume.shared.prune(connected: connected)
        coreFailed.formIntersection(connected)
        if let pending = pendingKeys,
           MultiSpeakerHAL.defaultOutput().flatMap({ MultiSpeakerHAL.uid(of: $0) }) != pending.uid {
            pendingKeys = nil
        }
        guard let current = session else {
            syncSingleMix()
            return
        }
        let alive = connected
        if !current.memberUIDs.allSatisfy(alive.contains) {
            stop()
            lastMessage = "출력 연결이 해제되어 동시 재생을 껐습니다."
            return
        }
        guard let output = MultiSpeakerHAL.defaultOutput() else { return }
        if output == current.device {
            markEngaged()
            // '모두 듣기' 중에 새 출력이 연결되면 함께 묶는다.
            if requestedMode == .all, !alive.subtracting(current.memberUIDs).isEmpty {
                reconfigure(alive, mode: .all) { [weak self] message in self?.report(message) }
            }
        } else if current.engaged || MultiSpeakerHAL.uid(of: output) != current.previousUID {
            // 사용자가 다른 출력을 골랐다. 그 선택은 그대로 두고 기기만 치운다.
            stop()
            lastMessage = "출력이 바뀌어 동시 재생을 껐습니다."
        }
    }

    // MARK: 한 대로 듣기

    /// 동시 재생을 끈 상태에서 지금 시스템 소리가 나가는 출력. 동시 재생 중이면 nil.
    var singleOutputUID: String? {
        isActive ? nil : MultiSpeakerHAL.defaultOutput().flatMap { MultiSpeakerHAL.uid(of: $0) }
    }

    /// 사용자가 직접 고른 출력 하나를 시스템 기본 출력으로 만든다. 동시 재생 중이면 그룹을 해제하면서 바로 넘긴다.
    /// 스피커 선택·비율·배치 저장값과 그룹의 '한 대만 듣기'는 건드리지 않는다.
    func selectSingleOutput(uid: String, onFailure: @escaping (String) -> Void) {
        lastMessage = nil
        guard let target = MultiSpeakerHAL.physicalOutputs().first(where: { $0.uid == uid }) else {
            onFailure("선택한 출력이 연결되어 있지 않아 바꾸지 않았습니다.")
            return
        }
        singleOutputRequest += 1
        let request = singleOutputRequest
        if isActive { stop(preferredUID: uid) }
        let before = MultiSpeakerHAL.defaultOutput()
        guard before != target.id else {
            objectWillChange.send()
            return
        }
        let failure = "'\(target.name)'(으)로 출력을 바꾸지 못했습니다. 사운드 설정에서 확인해 주세요."
        guard MultiSpeakerHAL.setDefaultOutput(target.id) else {
            onFailure(failure)
            return
        }
        objectWillChange.send()
        // 반영은 늦을 수 있다. 그사이 더 새 선택이나 수동 변경이 있었으면 그대로 두고 다시 쓰지 않는다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, request == self.singleOutputRequest, self.session == nil else { return }
            self.objectWillChange.send()
            if MultiSpeakerHAL.defaultOutput() == before { onFailure(failure) }
        }
    }

    // MARK: 메뉴

    /// 메인 메뉴의 '스피커' 한 항목. 마우스를 올리면 표준 하위 메뉴가 옆에 열린다.
    func makeMenuItem(onSettings: @escaping () -> Void,
                      onFailure: @escaping (String) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: "스피커", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "hifispeaker.2", accessibilityDescription: nil)
        item.submenu = SpeakerSubmenu(onSettings: onSettings, onFailure: onFailure)
        return item
    }
}

/// 테스트 곡. 모두 32초이며 원시값은 번들의 MP3 파일 이름이다.
enum SpeakerTestTrack: String, CaseIterable, Identifiable {
    case fullMix = "SpeakerFullMix"
    case delay = "SpeakerCheck"
    case level = "SpeakerEqualLevel"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fullMix: return "풍성한 음악"
        case .delay: return "딜레이 맞추기"
        case .level: return "음량 맞추기"
        }
    }

    var guide: String {
        switch self {
        case .fullMix: return "풍성한 음악으로 전체 음색과 공간감을 확인하세요."
        case .delay: return "8초와 20초부터 1초 간격으로 네 번씩 울립니다. 한 번씩만 들리도록 맞추세요."
        case .level: return "양쪽에 같은 신호가 나갑니다. 고급의 '한 대만 듣기'로 번갈아 들으며 음량을 비교하세요."
        }
    }
}

/// 스피커를 귀로 맞추기 위한 테스트 음악. process tap은 한툴 자신의 소리를 빼므로 별도 `afplay` 프로세스로 재생한다.
/// 사용자가 누를 때만 시작하고, 스피커 창을 닫거나 한툴을 끝내면 멈춘다. 반복은 한툴이 다시 띄우는 방식이라
/// 비정상 종료 때도 재생 중이던 한 번(32초)으로 끝난다.
@MainActor
final class SpeakerTestPlayer: ObservableObject {
    static let shared = SpeakerTestPlayer()

    private static let repeatKey = "multiSpeakerTestLoop"

    @Published private(set) var isPlaying = false
    /// 동시 재생 그룹이 켜지기를 기다리는 중.
    @Published private(set) var isPreparing = false
    @Published private(set) var errorMessage: String?
    @Published var repeats = UserDefaults.standard.object(forKey: repeatKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(repeats, forKey: Self.repeatKey) }
    }
    /// 고른 테스트 곡. 재생 중에 바꾸면 새 곡을 처음부터 재생한다.
    @Published var track = SpeakerTestTrack.delay {
        didSet { if track != oldValue { restartForNewTrack() } }
    }
    private var process: Process?
    /// 곡을 바꿔 이전 재생의 종료를 기다리는 중. 끝난 뒤에 새 곡을 띄워 소리가 겹치지 않게 한다.
    private var restartPending = false
    /// 테스트를 위해 직접 켠 그룹인지. 이미 켜져 있던 그룹은 테스트를 멈춰도 그대로 둔다.
    private var ownsGroup = false
    private var request = 0

    var isRunning: Bool { isPlaying || isPreparing }

    /// 필요하면 동시 재생 그룹을 켠 뒤, 그룹이 기본 출력이 되면 음악을 재생한다.
    func start() {
        stop()
        errorMessage = nil
        let controller = MultiSpeakerController.shared
        guard !controller.isSwitching else {
            errorMessage = "출력을 전환하는 중입니다. 잠시 뒤 다시 눌러 주세요."
            return
        }
        if !controller.isActive {
            controller.start { [weak self] message in
                self?.stop()
                self?.errorMessage = message
            }
            guard controller.isActive else { return }
            ownsGroup = true
        }
        isPreparing = true
        waitForGroup(request: request, attempt: 0)
    }

    private func waitForGroup(request: Int, attempt: Int) {
        guard request == self.request, isPreparing else { return }
        if MultiSpeakerController.shared.isPlaying {
            isPreparing = false
            launch()
        } else if attempt >= 50 {
            stop()
            errorMessage = "동시 재생이 준비되지 않아 테스트를 시작하지 못했습니다."
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.waitForGroup(request: request, attempt: attempt + 1)
            }
        }
    }

    /// 음악을 멈추고, 테스트용으로 켠 그룹이면 원래 출력·음량으로 되돌린다.
    func stop() {
        request += 1
        let running = process
        process = nil // 먼저 비워 종료 처리에서 다시 시작하지 않게 한다.
        restartPending = false
        if running?.isRunning == true { running?.terminate() }
        isPlaying = false
        isPreparing = false
        if ownsGroup {
            ownsGroup = false // 그룹 해제가 다시 이 함수를 불러도 한 번만 처리한다.
            MultiSpeakerController.shared.stop()
        }
    }

    /// 메뉴·출력 전환·연결 해제 등 어떤 이유로든 그룹이 꺼질 때.
    func groupWillStop() {
        ownsGroup = false
        stop()
    }

    /// 준비 중이거나 멈춘 상태면 다음 `launch()`가 고른 곡을 쓰므로 할 일이 없다.
    private func restartForNewTrack() {
        guard let running = process else { return }
        restartPending = true
        if running.isRunning { running.terminate() }
    }

    private func launch() {
        restartPending = false
        guard let url = Bundle.main.url(forResource: track.rawValue, withExtension: "mp3") else {
            stop()
            errorMessage = "테스트 음악 파일이 앱에 없습니다."
            return
        }
        let next = Process()
        next.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        next.arguments = [url.path]
        next.standardInput = FileHandle.nullDevice
        next.standardOutput = FileHandle.nullDevice
        next.standardError = FileHandle.nullDevice
        next.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async { self?.finished(finished) }
        }
        do {
            try next.run()
            process = next
            isPlaying = true
        } catch {
            stop()
            errorMessage = "테스트 음악을 재생하지 못했습니다."
        }
    }

    private func finished(_ finished: Process) {
        guard finished === process else { return }
        process = nil
        if restartPending {
            launch()
            return
        }
        let succeeded = finished.terminationReason == .exit && finished.terminationStatus == 0
        if succeeded && repeats {
            launch()
        } else {
            stop()
            if !succeeded { errorMessage = "테스트 음악 재생이 중단되었습니다. 출력 장치를 확인해 주세요." }
        }
    }
}

/// '스피커' 하위 메뉴. 머리말·모드·음량 행은 메뉴를 닫지 않고, 열린 동안의 상태 변화를 그대로 따라간다.
/// 펼쳐지는 항목은 없으며 자세한 설정은 독립 창에서 한다.
final class SpeakerSubmenu: NSMenu, NSMenuDelegate {
    private let onFailure: (String) -> Void
    private var observation: AnyCancellable?
    private var header: SpeakerHeaderView?
    private var levelRows: [SpeakerLevelRow] = []
    private let disconnectItem = NSMenuItem(title: "전체 연결 해제", action: nil, keyEquivalent: "")
    /// 연결된 출력 구성. 달라질 때만 항목을 다시 만들어, 끄는 중인 슬라이더가 바뀌지 않게 한다.
    private var shape: [String] = []

    @MainActor
    init(onSettings: @escaping () -> Void, onFailure: @escaping (String) -> Void) {
        // 설정은 항상 독립 스피커 창에서 열므로 `onSettings`는 쓰지 않는다.
        self.onFailure = { message in
            MultiSpeakerController.shared.report(message)
            onFailure(message)
        }
        super.init(title: "스피커")
        autoenablesItems = false
        delegate = self
        let controller = MultiSpeakerController.shared
        controller.startListening()
        rebuild()
        // willSet 알림이므로 값이 바뀐 다음에 읽는다. 메뉴 추적 중에도 도는 main queue를 쓴다.
        observation = controller.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refresh() } }
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated { rebuild() }
    }

    @MainActor
    private func rebuild() {
        let outputs = MultiSpeakerHAL.physicalOutputs()
        shape = outputs.map(\.uid)
        removeAllItems()
        levelRows = []

        let header = SpeakerHeaderView(onFailure: onFailure)
        self.header = header
        addViewItem(header)
        addViewItem(levelRow(uid: nil, name: "전체 음량"))
        addItem(.separator())
        for output in outputs {
            addViewItem(levelRow(uid: output.uid, name: output.name))
        }
        addItem(.separator())

        disconnectItem.target = self
        disconnectItem.action = #selector(disconnect)
        addItem(disconnectItem)
        let settings = NSMenuItem(title: "스피커 설정…", action: #selector(openSettings), keyEquivalent: "")
        settings.target = self
        addItem(settings)
        refresh()
    }

    @MainActor
    private func levelRow(uid: String?, name: String) -> SpeakerLevelRow {
        let row = SpeakerLevelRow(uid: uid, name: name, onFailure: onFailure)
        levelRows.append(row)
        return row
    }

    private func addViewItem(_ view: NSView) {
        let item = NSMenuItem()
        item.view = view
        addItem(item)
    }

    @MainActor
    private func refresh() {
        guard shape == MultiSpeakerHAL.physicalOutputs().map(\.uid) else {
            rebuild()
            return
        }
        let controller = MultiSpeakerController.shared
        disconnectItem.isHidden = !(controller.isActive || controller.isSwitching)
        header?.refresh()
        levelRows.forEach { $0.refresh() }
    }

    @MainActor
    @objc private func disconnect() {
        MultiSpeakerController.shared.stop()
    }

    @objc private func openSettings() {
        // 메뉴가 닫힌 다음에 창을 앞으로 가져온다.
        DispatchQueue.main.async { MainActor.assumeIsolated { SpeakerWindowController.shared.show() } }
    }
}

/// 스피커 아이콘·실제 출력 상태·듣기 모드.
private final class SpeakerHeaderView: NSView {
    private let onFailure: (String) -> Void
    private let statusLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(labelWithString: "")
    private let modes = NSSegmentedControl()

    @MainActor
    init(onFailure: @escaping (String) -> Void) {
        self.onFailure = onFailure
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 76))
        autoresizingMask = [.width]

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "hifispeaker.2.fill", accessibilityDescription: "스피커")
        icon.contentTintColor = .controlAccentColor
        statusLabel.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        statusLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.lineBreakMode = .byTruncatingTail
        for label in [statusLabel, messageLabel] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let all = MultiSpeakerController.ListenMode.allCases
        modes.segmentCount = all.count
        modes.trackingMode = .selectOne
        modes.segmentDistribution = .fillEqually
        for mode in all { modes.setLabel(mode.title, forSegment: mode.rawValue) }
        modes.target = self
        modes.action = #selector(changeListenMode)
        modes.setAccessibilityLabel("듣기 방식")

        for view in [icon, statusLabel, modes, messageLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: statusLabel.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 22),
            statusLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            statusLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            modes.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 8),
            modes.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            modes.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            messageLabel.topAnchor.constraint(equalTo: modes.bottomAnchor, constant: 4),
            messageLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            messageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @MainActor
    func refresh() {
        let controller = MultiSpeakerController.shared
        statusLabel.stringValue = controller.outputSummary
        statusLabel.toolTip = controller.outputSummary
        modes.selectedSegment = controller.listenMode.rawValue
        modes.isEnabled = !controller.isSwitching
        let message = controller.lastMessage ?? controller.hardwareWarning
        messageLabel.stringValue = message ?? ""
        messageLabel.toolTip = message
    }

    @MainActor
    @objc private func changeListenMode() {
        guard let mode = MultiSpeakerController.ListenMode(rawValue: modes.selectedSegment) else { return }
        MultiSpeakerController.shared.setListenMode(mode, onFailure: onFailure)
        refresh()
    }
}

/// 선택 표시·이름·%와 음소거 단추·슬라이더. `uid`가 nil이면 전체 음량이다.
final class SpeakerLevelRow: NSView {
    private let uid: String?
    private let name: String
    private let onFailure: (String) -> Void
    // 라디오로 만든 NSButton은 setButtonType(.switch) 뒤에도 라디오처럼 동작해 해제되지 않으므로 둘을 따로 둔다.
    private let radio = NSButton(radioButtonWithTitle: "", target: nil, action: nil)
    private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var titleLabel: NSTextField?
    private let percentLabel = NSTextField(labelWithString: "")
    private let muteButton = NSButton()
    private let slider = NSSlider()

    @MainActor
    init(uid: String?, name: String, onFailure: @escaping (String) -> Void) {
        self.uid = uid
        self.name = name
        self.onFailure = onFailure
        super.init(frame: NSRect(x: 0, y: 0, width: 300, height: 46))
        autoresizingMask = [.width]

        // 출력 줄은 이름까지 선택 단추라 원(체크 상자)과 이름 어느 쪽을 눌러도 된다.
        let title: NSView
        let choices = uid == nil ? [] : [radio, checkbox]
        if uid == nil {
            let label = NSTextField(labelWithString: name)
            label.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
            titleLabel = label
            title = label
        } else {
            title = checkbox
        }
        for button in choices {
            button.title = name
            button.font = .menuFont(ofSize: 0)
            button.cell?.lineBreakMode = .byTruncatingMiddle
            button.toolTip = name
            button.target = self
            button.action = #selector(choose)
            button.setAccessibilityLabel("\(name) 선택")
        }
        for view in choices + [title] {
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        percentLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        percentLabel.textColor = .secondaryLabelColor
        percentLabel.alignment = .right
        percentLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        muteButton.isBordered = false
        muteButton.imagePosition = .imageOnly
        muteButton.setButtonType(.momentaryChange)
        muteButton.target = self
        muteButton.action = #selector(toggleMute)

        slider.minValue = 0
        slider.maxValue = Double(SpeakerLevel.maximum)
        slider.numberOfTickMarks = 3 // 0 · 100(원래 출력) · 200%
        slider.controlSize = .small
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(slid)
        slider.setAccessibilityLabel(uid == nil ? name : "\(name) 상대 음량")

        let controls: [NSView] = [percentLabel, muteButton, slider]
        for view in (uid == nil ? [title] : choices) + controls {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            title.trailingAnchor.constraint(lessThanOrEqualTo: percentLabel.leadingAnchor, constant: -8),
            percentLabel.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            percentLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            percentLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
            muteButton.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 23),
            muteButton.centerYAnchor.constraint(equalTo: slider.centerYAnchor),
            muteButton.widthAnchor.constraint(equalToConstant: 22),
            muteButton.heightAnchor.constraint(equalToConstant: 18),
            slider.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
            slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 38),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])
        if uid != nil {
            NSLayoutConstraint.activate([
                radio.leadingAnchor.constraint(equalTo: checkbox.leadingAnchor),
                radio.centerYAnchor.constraint(equalTo: checkbox.centerYAnchor),
                radio.trailingAnchor.constraint(lessThanOrEqualTo: percentLabel.leadingAnchor, constant: -8)
            ])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @MainActor
    func refresh() {
        let controller = MultiSpeakerController.shared
        let value: Float
        let muted: Bool
        let actual: Float? = uid.flatMap { controller.deviceVolumeTarget(uid: $0) == nil ? nil : controller.actualVolume(uid: $0) }
        if let uid {
            let preference = controller.preference(for: uid)
            value = preference.gain
            muted = preference.muted
            let mode = controller.listenMode
            let listening = controller.isListening(uid: uid)
            radio.isHidden = mode != .single
            checkbox.isHidden = mode == .single
            for button in [radio, checkbox] {
                button.state = listening ? .on : .off
                button.isEnabled = mode != .all && !controller.isSwitching
            }
            slider.alphaValue = listening ? 1 : 0.4
            muteButton.alphaValue = listening ? 1 : 0.4
            muteButton.isEnabled = true
        } else {
            let volume = controller.outputVolume
            value = volume ?? controller.masterVolume
            muted = controller.isOutputMuted
            slider.isEnabled = volume != nil && !controller.isSwitching
            muteButton.isEnabled = controller.canMuteOutput
        }
        let shown = actual ?? value
        let percent = Int((shown * 100).rounded())
        slider.maxValue = Double(actual == nil ? SpeakerLevel.maximum : 1)
        slider.numberOfTickMarks = actual == nil ? 3 : 2
        slider.floatValue = shown
        slider.setAccessibilityValueDescription("\(percent)퍼센트")
        if uid != nil {
            slider.setAccessibilityLabel(actual == nil ? "\(name) 상대 음량" : "\(name) 음량")
        }
        if actual != nil {
            slider.toolTip = "이 스피커의 현재 실제 음량"
        } else if uid != nil && !controller.isActive {
            slider.toolTip = "상대 음량과 음소거는 저장되며 함께 들을 때 적용됩니다."
        } else {
            slider.toolTip = value > 1 && !controller.isMixApplied ? "100%를 넘는 증폭은 정밀 믹싱이 적용되어야 들립니다." : nil
        }
        if let uid {
            percentLabel.stringValue = actual == nil ? controller.shareText(uid: uid) : "음량 \(percent)%"
        } else {
            percentLabel.stringValue = "\(percent)%"
            titleLabel?.stringValue = controller.isActive ? "전체 조절" : name
            slider.setAccessibilityLabel(titleLabel?.stringValue ?? name)
        }
        muteButton.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                   accessibilityDescription: nil)
        muteButton.contentTintColor = muted ? .systemRed : .secondaryLabelColor
        muteButton.setAccessibilityLabel(uid == nil ? "전체 음소거" : "\(name) 음소거")
        muteButton.setAccessibilityValue(muted ? "켜짐" : "꺼짐")
        muteButton.toolTip = muted && uid.map({ controller.isPlaying && !controller.canSilence(uid: $0) }) == true
            ? "이 출력은 정밀 믹싱이 적용되어야 꺼집니다."
            : (muted ? "음소거 해제" : "음소거")
    }

    @MainActor
    @objc private func choose(_ sender: NSButton) {
        guard let uid else { return }
        MultiSpeakerController.shared.chooseOutput(uid: uid, name: name, selected: sender.state == .on,
                                                   onFailure: onFailure)
        refresh()
    }

    @MainActor
    @objc private func slid() {
        let controller = MultiSpeakerController.shared
        if let uid, controller.deviceVolumeTarget(uid: uid) != nil {
            controller.setDeviceVolume(slider.floatValue, uid: uid)
        } else if let uid {
            var preference = controller.preference(for: uid)
            preference.name = name
            preference.gain = controller.adjustedLevel(slider.floatValue)
            controller.setPreference(preference, for: uid)
        } else {
            controller.setOutputVolume(slider.floatValue)
        }
        refresh()
    }

    @MainActor
    @objc private func toggleMute() {
        let controller = MultiSpeakerController.shared
        if let uid {
            var preference = controller.preference(for: uid)
            preference.name = name
            preference.muted.toggle()
            controller.setPreference(preference, for: uid)
        } else {
            controller.toggleOutputMute()
        }
        refresh()
    }
}
