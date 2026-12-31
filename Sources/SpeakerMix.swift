import CoreAudio
import Foundation
import IOKit

/// 스피커 하나에 보낼 소리의 배치.
enum SpeakerLayout: String, CaseIterable, Identifiable {
    case stereo, left, right

    var id: String { rawValue }
    var title: String {
        switch self {
        case .stereo: return "양쪽(스테레오)"
        case .left: return "왼쪽 소리만"
        case .right: return "오른쪽 소리만"
        }
    }
}

/// 전체 음량과 스피커별 비율을 실제 출력 값으로 나눈다. 1이 원래 출력이다.
/// 전체 음량의 100% 초과분은 스피커별 값에 섞지 않고 모든 스피커에 같은 배율로 곱해, 맞춰 둔 밸런스를 유지한다.
struct SpeakerLevel {
    static let maximum: Float = 2
    /// 하드웨어 음량이 있는 출력에 쓰는 음량(0...1).
    let hardware: Float
    /// 하드웨어 음량이 있는 출력에 함께 곱하는 소프트웨어 배율(1 이상).
    let boost: Float
    /// 하드웨어 음량이 없는 출력의 소프트웨어 배율.
    let softwareOnly: Float

    /// `ownLimit`은 이 출력 몫의 상한. 실제 음량을 그대로 보여 주는 내장 출력은 1이라, 몫이 숨은 증폭이 되지 않는다.
    init(master: Float, gain: Float, ownLimit: Float = maximum) {
        let common = max(1, master)
        let own = min(ownLimit, min(1, master) * gain)
        hardware = min(1, own)
        boost = min(Self.maximum, max(1, own) * common)
        // 100% 이하는 기존 감쇄 곡선, 초과는 선형. 두 식은 100%에서 이어진다.
        softwareOnly = min(Self.maximum, (own <= 1 ? own * own : own) * common)
    }
}

/// 정밀 믹싱의 계산부. 장치 없이도 같은 코드를 돌려 볼 수 있게 엔진에서 나눴다.
/// 실시간 스레드에서 쓰므로 포인터와 값만 가진 struct이며, 버퍼는 소유한 쪽이 `deallocate()`한다.
struct SpeakerMixRenderer {
    private static let capacity = 64
    static let maxDelayMilliseconds = 3000
    /// 한 번의 IO 블록으로 받을 수 있는 최대 프레임.
    private static let blockMargin = 16_384

    /// 출력 채널마다 [원본 왼쪽 계수, 원본 오른쪽 계수]. 메인 스레드가 쓰고 IOProc이 읽는다.
    private let matrix = UnsafeMutablePointer<Float>.allocate(capacity: capacity * 2)
    /// IOProc이 0이 아닌 입력을 한 번이라도 받으면 1.
    private let signal = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
    /// 출력 채널마다 목표 지연(프레임). 메인 스레드가 쓰고 IOProc이 읽는다.
    private let delays = UnsafeMutablePointer<Int32>.allocate(capacity: capacity)
    /// IOProc 전용: 지금 적용 중인 계수(목표로 서서히 이동)와 출력 스트림별 리미터 이득.
    private let current = UnsafeMutablePointer<Float>.allocate(capacity: capacity * 2)
    private let limiter = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    /// IOProc 전용: 지금 적용 중인 지연(무음인 채널은 -1)과 지연 버퍼의 쓰기 위치.
    private let applied = UnsafeMutablePointer<Int32>.allocate(capacity: capacity)
    private let position = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    /// 원본 스테레오를 담는 지연 버퍼. 새로 0으로 만들어 이전 소리가 남지 않는다.
    private let ring: UnsafeMutablePointer<Float>
    private let mask: Int
    private let sampleRate: Double
    /// tap 앞에 있는 마이크 입력 스트림 수.
    private let skip: Int
    // 계수는 약 10ms 시정수로 따라가고, 리미터는 약 200ms에 걸쳐 풀린다.
    private let smoothing: Float
    private let release: Float

    var heardSignal: Bool { signal.pointee != 0 }

    init(sampleRate: Double, skip: Int) {
        self.sampleRate = sampleRate
        self.skip = skip
        smoothing = Float(1 - exp(-1 / (0.010 * sampleRate)))
        release = Float(1 - exp(-1 / (0.200 * sampleRate)))
        matrix.initialize(repeating: 0, count: Self.capacity * 2)
        signal.initialize(to: 0)
        current.initialize(repeating: 0, count: Self.capacity * 2)
        limiter.initialize(repeating: 1, count: Self.capacity)
        delays.initialize(repeating: 0, count: Self.capacity)
        applied.initialize(repeating: -1, count: Self.capacity)
        position.initialize(to: 0)
        var ringFrames = 1
        while ringFrames < Int(sampleRate) * Self.maxDelayMilliseconds / 1000 + Self.blockMargin { ringFrames <<= 1 }
        ring = UnsafeMutablePointer<Float>.allocate(capacity: ringFrames * 2)
        ring.initialize(repeating: 0, count: ringFrames * 2)
        mask = ringFrames - 1
    }

    func deallocate() {
        matrix.deallocate()
        signal.deallocate()
        current.deallocate()
        limiter.deallocate()
        delays.deallocate()
        applied.deallocate()
        position.deallocate()
        ring.deallocate()
    }

    /// 기기별 배치와 소프트웨어 음량을 반영한다. 여러 채널 기기는 앞의 두 채널만 쓴다.
    func update(_ members: [SpeakerMixEngine.Member],
                _ settings: [String: (layout: SpeakerLayout, gain: Float, delayMilliseconds: Int)]) {
        var base = 0
        for member in members {
            let setting = settings[member.uid] ?? (.stereo, 0, 0)
            let milliseconds = min(Self.maxDelayMilliseconds, max(0, setting.delayMilliseconds))
            let frames = Int32((Double(milliseconds) * sampleRate / 1000).rounded())
            for offset in 0..<member.channels where base + offset < Self.capacity {
                var fromLeft: Float = 0
                var fromRight: Float = 0
                if offset < 2 {
                    switch setting.layout {
                    case .left: fromLeft = 1
                    case .right: fromRight = 1
                    case .stereo:
                        if member.channels == 1 { fromLeft = 0.5; fromRight = 0.5 }
                        else if offset == 0 { fromLeft = 1 }
                        else { fromRight = 1 }
                    }
                }
                delays[base + offset] = frames
                matrix[(base + offset) * 2] = fromLeft * setting.gain
                matrix[(base + offset) * 2 + 1] = fromRight * setting.gain
            }
            base += member.channels
        }
    }

    /// 정리 직전에 내보내는 소리만 0으로 만든다.
    func silence() {
        matrix.update(repeating: 0, count: Self.capacity * 2)
    }

    func render(_ inputs: UnsafeMutableAudioBufferListPointer, _ outputs: UnsafeMutableAudioBufferListPointer) {
        let capacity = Self.capacity
        let margin = Self.blockMargin
        var blockFrames = 0
        for buffer in outputs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            if blockFrames == 0, buffer.mNumberChannels > 0 {
                blockFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * Int(buffer.mNumberChannels))
            }
        }
        let start = position.pointee
        var frames = 0
        // tap 입력은 Float32 스테레오(인터리브 1개 또는 모노 2개).
        if inputs.count > skip, let first = inputs[skip].mData, inputs[skip].mNumberChannels > 0 {
            let leftStride = Int(inputs[skip].mNumberChannels)
            let left = first.assumingMemoryBound(to: Float.self)
            var right = leftStride > 1 ? left + 1 : left
            var rightStride = leftStride
            frames = Int(inputs[skip].mDataByteSize) / (MemoryLayout<Float>.size * leftStride)
            if leftStride == 1, inputs.count > skip + 1, let second = inputs[skip + 1].mData {
                right = second.assumingMemoryBound(to: Float.self)
                rightStride = 1
                frames = min(frames, Int(inputs[skip + 1].mDataByteSize) / MemoryLayout<Float>.size)
            }
            frames = min(frames, margin)
            for frame in 0..<frames {
                let index = ((start &+ frame) & mask) * 2
                let l = left[frame * leftStride]
                let r = right[frame * rightStride]
                ring[index] = l
                ring[index + 1] = r
                if signal.pointee == 0, abs(l) > 0.000_001 || abs(r) > 0.000_001 { signal.pointee = 1 }
            }
        }
        // 입력이 빈 구간은 무음으로 채워, 지연된 옛 소리가 나중에 다시 나오지 않게 한다.
        let total = max(frames, min(blockFrames, margin))
        for frame in frames..<total {
            let index = ((start &+ frame) & mask) * 2
            ring[index] = 0
            ring[index + 1] = 0
        }
        position.pointee = start &+ total

        var channel = 0
        for buffer in outputs {
            let stride = Int(buffer.mNumberChannels)
            guard stride > 0, let data = buffer.mData else { continue }
            let samples = data.assumingMemoryBound(to: Float.self)
            let count = min(total, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * stride))
            let first = channel
            for offset in 0..<stride {
                if channel < capacity, count > 0 {
                    let fromLeft = matrix[channel * 2]
                    let fromRight = matrix[channel * 2 + 1]
                    let target = Int(delays[channel])
                    var gainLeft = current[channel * 2]
                    var gainRight = current[channel * 2 + 1]
                    let audible = fromLeft != 0 || fromRight != 0 || gainLeft != 0 || gainRight != 0
                    // 직전이 무음이면 전환 없이 새 지연에서 시작한다(지연 안 된 소리가 먼저 새지 않게).
                    let previous = applied[channel] < 0 ? target : Int(applied[channel])
                    applied[channel] = audible ? Int32(target) : -1
                    if audible {
                        for frame in 0..<count {
                            let index = ((start &+ frame &- target) & mask) * 2
                            gainLeft += (fromLeft - gainLeft) * smoothing
                            gainRight += (fromRight - gainRight) * smoothing
                            var value = ring[index] * gainLeft + ring[index + 1] * gainRight
                            if previous != target {
                                // 지연을 바꾼 블록은 이전 위치에서 새 위치로 서서히 넘겨 튀는 소리를 줄인다.
                                let old = ((start &+ frame &- previous) & mask) * 2
                                let before = ring[old] * gainLeft + ring[old + 1] * gainRight
                                value = before + (value - before) * (Float(frame + 1) / Float(count))
                            }
                            samples[frame * stride + offset] = value
                        }
                    }
                    // 거의 도달하면 목표값으로 맞춰, 음소거한 채널이 완전히 0이 되게 한다.
                    current[channel * 2] = abs(fromLeft - gainLeft) < 0.000_1 ? fromLeft : gainLeft
                    current[channel * 2 + 1] = abs(fromRight - gainRight) < 0.000_1 ? fromRight : gainRight
                }
                channel += 1
            }
            // 피크 리미터: 넘치는 순간 바로 줄이고 천천히 푼다. 한 스트림의 채널은 같은 이득을 써 좌우가 쏠리지 않는다.
            guard first < capacity, count > 0 else { continue }
            var gain = limiter[first]
            for frame in 0..<count {
                var peak: Float = 0
                for offset in 0..<stride { peak = max(peak, abs(samples[frame * stride + offset])) }
                gain += (1 - gain) * release
                if peak * gain > 1 { gain = 1 / peak }
                if gain < 1 {
                    for offset in 0..<stride { samples[frame * stride + offset] *= gain }
                }
            }
            limiter[first] = gain > 0.999_9 ? 1 : gain
        }
    }
}

/// 정밀 믹싱: 한툴을 뺀 시스템 소리를 process tap으로 받아, 스피커마다 채널 배치·음량·지연을 적용해 다시 내보낸다.
/// 소리는 메모리에서 바로 출력으로 옮기기만 하며 저장하거나 전송하지 않는다.
/// tap과 통합 기기는 모두 비공개라서 한툴이 종료되면(비정상 종료 포함) macOS가 함께 없애고 원래 소리가 돌아온다.
/// IOProc이 실시간 스레드에서 돌기 때문에 이 타입은 어떤 actor에도 속하지 않는다.
final class SpeakerMixEngine {
    struct Member {
        let uid: String
        let channels: Int
    }

    static let maxDelayMilliseconds = SpeakerMixRenderer.maxDelayMilliseconds

    private var renderer: SpeakerMixRenderer?
    private var sampleRate: Double = 48_000
    private var rateListener: AudioObjectPropertyListenerBlock?
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let members: [Member]

    /// 원본 소리를 끄고 한툴이 대신 내보내는 상태인지. false면 권한·신호 확인용(무음 출력).
    let replacesOriginal: Bool

    var heardSignal: Bool { renderer?.heardSignal == true }

    /// `members`의 첫 기기가 시계 기준이다. 실패하면 만든 것을 모두 치우고 nil.
    /// `onSampleRateChange`는 지연 프레임 계산이 달라질 때 메인 스레드에서 불린다.
    /// `tappedDeviceUID`가 있으면 그 출력으로 가는 소리만 받아, 다른 출력의 소리는 건드리지 않는다.
    init?(members: [Member], replacesOriginal: Bool, tappedDeviceUID: String? = nil, onSampleRateChange: @escaping () -> Void) {
        self.members = members
        self.replacesOriginal = replacesOriginal
        // 자기 소리를 제외하지 못하면 되먹임이 생기므로 시작하지 않는다.
        guard let main = members.first, let own = Self.ownProcessObject() else { return nil }

        let description = tappedDeviceUID.map {
            CATapDescription(excludingProcesses: [own], deviceUID: $0, stream: 0)
        } ?? CATapDescription(stereoGlobalTapButExcludeProcesses: [own])
        description.name = "한툴 스피커 정밀 믹싱"
        description.isPrivate = true
        description.muteBehavior = replacesOriginal ? .mutedWhenTapped : .unmuted
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr, tap != kAudioObjectUnknown else { return nil }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "한툴 스피커 정밀 믹싱",
            kAudioAggregateDeviceUIDKey: MultiSpeakerHAL.uidPrefix + "mix." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0, // 스피커마다 채널이 따로 있어야 좌우를 나눌 수 있다.
            kAudioAggregateDeviceMainSubDeviceKey: main.uid,
            kAudioAggregateDeviceSubDeviceListKey: members.map { member -> [String: Any] in
                [kAudioSubDeviceUIDKey: member.uid,
                 kAudioSubDeviceDriftCompensationKey: member.uid == main.uid ? 0 : 1]
            },
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString,
                                               kAudioSubTapDriftCompensationKey: 1] as [String: Any]]
        ]
        guard AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device) == noErr,
              device != kAudioObjectUnknown else {
            stop()
            return nil
        }

        guard let rate = Self.nominalSampleRate(of: device), rate > 0 else {
            stop()
            return nil
        }
        sampleRate = rate

        // 마이크가 함께 있는 출력의 입력 스트림은 tap 앞에 온다. 그 수만큼 건너뛰고 켜지도 않는다.
        let skip = members.reduce(0) { total, member in
            total + (MultiSpeakerHAL.device(uid: member.uid).map(MultiSpeakerHAL.inputStreamCount) ?? 0)
        }
        let renderer = SpeakerMixRenderer(sampleRate: rate, skip: skip)
        self.renderer = renderer
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, _, output, _ in
            renderer.render(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)),
                            UnsafeMutableAudioBufferListPointer(output))
        }
        guard status == noErr, let proc, skip == 0 || Self.disableInputStreams(skip, device: device, proc: proc),
              AudioDeviceStart(device, proc) == noErr else {
            stop()
            return nil
        }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let current = Self.nominalSampleRate(of: self.device), current != self.sampleRate else { return }
            onSampleRateChange()
        }
        var address = MultiSpeakerHAL.address(kAudioDevicePropertyNominalSampleRate)
        if AudioObjectAddPropertyListenerBlock(device, &address, .main, listener) == noErr { rateListener = listener }
    }

    private static func nominalSampleRate(of device: AudioObjectID) -> Double? {
        var address = MultiSpeakerHAL.address(kAudioDevicePropertyNominalSampleRate)
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    /// 앞쪽 `count`개 입력 스트림(마이크)을 이 IOProc에서 끈다. tap 스트림이 남지 않으면 실패.
    private static func disableInputStreams(_ count: Int, device: AudioObjectID, proc: AudioDeviceIOProcID) -> Bool {
        let total = MultiSpeakerHAL.inputStreamCount(device)
        guard total > count else { return false }
        // AudioHardwareIOProcStreamUsage: 포인터, UInt32 개수, UInt32 배열.
        let header = MemoryLayout<UnsafeMutableRawPointer>.size
        let size = header + MemoryLayout<UInt32>.size * (total + 1)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<UnsafeMutableRawPointer>.alignment)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(total), toByteOffset: header, as: UInt32.self)
        for stream in 0..<total {
            raw.storeBytes(of: stream < count ? 0 : 1,
                           toByteOffset: header + MemoryLayout<UInt32>.size * (stream + 1), as: UInt32.self)
        }
        var address = MultiSpeakerHAL.address(kAudioDevicePropertyIOProcStreamUsage, kAudioDevicePropertyScopeInput)
        return AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(size), raw) == noErr
    }

    func update(_ settings: [String: (layout: SpeakerLayout, gain: Float, delayMilliseconds: Int)]) {
        guard replacesOriginal else { return }
        renderer?.update(members, settings)
    }

    /// 정리 직전에 내보내는 소리만 0으로 만든다. 원본 음소거는 `stop()`까지 유지된다.
    func silence() {
        renderer?.silence()
    }

    func stop() {
        if let rateListener {
            var address = MultiSpeakerHAL.address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(device, &address, .main, rateListener)
            self.rateListener = nil
        }
        if let proc {
            AudioDeviceStop(device, proc)
            AudioDeviceDestroyIOProcID(device, proc)
            self.proc = nil
        }
        if device != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(device)
            device = AudioObjectID(kAudioObjectUnknown)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }

    deinit {
        stop()
        renderer?.deallocate()
    }

    private static func ownProcessObject() -> AudioObjectID? {
        var address = MultiSpeakerHAL.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = ProcessInfo.processInfo.processIdentifier
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(MultiSpeakerHAL.system, &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }
}

/// 외장 모니터 스피커의 DDC/CI 음량(VCP 0x62). Apple Silicon의 `IOAVService`를 쓰며 모든 호출은 블로킹이라
/// `MonitorVolume`의 직렬 큐에서만 부른다.
private enum MonitorDDC {
    private typealias Create = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias Transfer = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    private typealias CopyEDID = @convention(c) (CFTypeRef, UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn

    private static let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(handle, name).map { unsafeBitCast($0, to: type) }
    }
    private static let create = symbol("IOAVServiceCreateWithService", as: Create.self)
    private static let read = symbol("IOAVServiceReadI2C", as: Transfer.self)
    private static let write = symbol("IOAVServiceWriteI2C", as: Transfer.self)
    private static let copyEDID = symbol("IOAVServiceCopyEDID", as: CopyEDID.self)

    private static let chip: UInt32 = 0x37
    private static let host: UInt32 = 0x51
    private static let volumeCode: UInt8 = 0x62

    /// EDID의 모니터 이름(최대 13자).
    private static func monitorName(_ service: CFTypeRef) -> String? {
        var data: Unmanaged<CFData>?
        guard let copyEDID, copyEDID(service, &data) == KERN_SUCCESS,
              let edid = data?.takeRetainedValue() as Data? else { return nil }
        let bytes = [UInt8](edid)
        for offset in [54, 72, 90, 108] where bytes.count >= offset + 18
            && bytes[offset] == 0 && bytes[offset + 1] == 0 && bytes[offset + 3] == 0xFC {
            let text = bytes[(offset + 5)..<(offset + 18)].prefix { $0 != 0x0A && $0 != 0 }
            return String(bytes: text, encoding: .ascii)?.trimmingCharacters(in: .whitespaces)
        }
        return ""
    }

    /// 연결된 외장 화면이 정확히 하나이고 그 이름이 `name`일 때만 돌려준다. 다른 화면을 건드리지 않기 위해 매번 확인한다.
    static func service(named name: String) -> CFTypeRef? {
        var iterator: io_iterator_t = 0
        guard let create, IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"),
                                                       &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var found: [(service: CFTypeRef, name: String)] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let location = IORegistryEntryCreateCFProperty(entry, "Location" as CFString, nil, 0)?
                .takeRetainedValue() as? String
            guard location == "External", let service = create(nil, entry)?.takeRetainedValue(),
                  let title = monitorName(service) else { continue }
            found.append((service, title))
        }
        let wanted = name.trimmingCharacters(in: .whitespaces)
        guard found.count == 1, !found[0].name.isEmpty,
              found[0].name.caseInsensitiveCompare(wanted) == .orderedSame else { return nil }
        return found[0].service
    }

    private static func send(_ payload: [UInt8], to service: CFTypeRef) -> Bool {
        guard let write else { return false }
        var packet = [0x80 | UInt8(payload.count)] + payload
        packet.append(packet.reduce(0x6E ^ UInt8(host), ^))
        var succeeded = false
        // 한 번만 보내면 무시하는 모니터가 있어 두 번 보낸다.
        for _ in 0..<2 {
            usleep(10_000)
            let status = packet.withUnsafeMutableBytes {
                write(service, chip, host, $0.baseAddress!, UInt32($0.count))
            }
            succeeded = succeeded || status == KERN_SUCCESS
        }
        return succeeded
    }

    static func volume(of service: CFTypeRef) -> (current: UInt16, maximum: UInt16)? {
        guard let read else { return nil }
        for _ in 0..<3 {
            guard send([0x01, volumeCode], to: service) else { continue }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 11)
            let status = reply.withUnsafeMutableBytes { read(service, chip, 0, $0.baseAddress!, UInt32($0.count)) }
            guard status == KERN_SUCCESS, reply[0] == 0x6E else { continue }
            // 길이 바이트는 IOAVService가 offset 값으로 덮어쓴다. 정해진 값(0x88)으로 checksum을 검증한다.
            reply[1] = 0x88
            guard reply[2] == 0x02, reply[3] == 0, reply[4] == volumeCode,
                  reply.prefix(10).reduce(0x50, ^) == reply[10] else { continue }
            let maximum = UInt16(reply[6]) << 8 | UInt16(reply[7])
            let current = UInt16(reply[8]) << 8 | UInt16(reply[9])
            guard maximum > 0, current <= maximum else { continue }
            return (current, maximum)
        }
        return nil
    }

    static func setVolume(_ value: UInt16, of service: CFTypeRef) -> Bool {
        send([0x03, volumeCode, UInt8(value >> 8), UInt8(value & 0xFF)], to: service)
    }
}

/// 모니터 음량의 상태를 기억한다. 화면·트랙패드는 기억한 값만 읽고, I2C는 뒤에서 처리하며 최신 값만 보낸다.
@MainActor
final class MonitorVolume {
    static let shared = MonitorVolume()

    enum State { case probing, ready, unavailable }

    private struct Monitor {
        var state = State.probing
        var current: UInt16 = 0
        var maximum: UInt16 = 100
        /// 모니터에 실제로 있다고 확인한 마지막 값.
        var confirmed: UInt16?
        var version = 0
        var readAt = Date()
    }

    /// 그룹 해제 뒤 아직 되돌리지 못한 원래 음량.
    private static let restoreKey = "multiSpeakerMonitorRestore"
    private let queue = DispatchQueue(label: "com.local.screentranslator.ddc", qos: .userInitiated)
    private var monitors: [String: Monitor] = [:]
    private var queued: [String: UInt16] = [:]
    private var writing: Set<String> = []
    var onChange: (() -> Void)?

    static func isDisplayAudio(_ device: AudioDeviceID) -> Bool {
        var address = MultiSpeakerHAL.address(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr
            && (transport == kAudioDeviceTransportTypeDisplayPort || transport == kAudioDeviceTransportTypeHDMI)
    }

    /// 처음 묻는 디스플레이 오디오는 뒤에서 검사를 시작하고 `.probing`을 돌려준다.
    func state(uid: String, device: AudioDeviceID) -> State {
        if let monitor = monitors[uid] { return monitor.state }
        guard Self.isDisplayAudio(device) else { return .unavailable }
        let name = MultiSpeakerHAL.name(of: device)
        let sameName = MultiSpeakerHAL.physicalOutputs().filter { Self.isDisplayAudio($0.id) && $0.name == name }
        monitors[uid] = Monitor(state: sameName.count == 1 ? .probing : .unavailable)
        guard sameName.count == 1 else { return .unavailable }
        query(uid: uid, name: name, attempts: 3)
        return .probing
    }

    /// 모니터 버튼으로 바꾼 값을 따라간다. 2초에 한 번만 읽는다.
    func refresh(uid: String, device: AudioDeviceID) {
        guard let monitor = monitors[uid], monitor.state == .ready, !writing.contains(uid),
              Date().timeIntervalSince(monitor.readAt) > 2 else { return }
        monitors[uid]?.readAt = Date()
        query(uid: uid, name: MultiSpeakerHAL.name(of: device), attempts: 1)
    }

    private func query(uid: String, name: String, attempts: Int) {
        let version = monitors[uid]?.version
        queue.async {
            var result: (current: UInt16, maximum: UInt16)?
            for attempt in 0..<attempts where result == nil {
                if attempt > 0 { usleep(500_000) }
                result = MonitorDDC.service(named: name).flatMap { MonitorDDC.volume(of: $0) }
            }
            let reading = result
            DispatchQueue.main.async { MainActor.assumeIsolated { self.received(reading, uid: uid, version: version) } }
        }
    }

    private func received(_ result: (current: UInt16, maximum: UInt16)?, uid: String, version: Int?) {
        guard var monitor = monitors[uid], monitor.version == version else { return }
        let probing = monitor.state == .probing
        guard let result else {
            guard probing else { return } // 갱신 실패는 기억한 값을 그대로 둔다.
            monitor.state = .unavailable
            monitors[uid] = monitor
            onChange?()
            return
        }
        let changed = probing || monitor.current != result.current
        monitor.state = .ready
        monitor.current = result.current
        monitor.maximum = result.maximum
        monitor.confirmed = result.current
        monitors[uid] = monitor
        if probing, let original = pendingRestores[uid] { write(UInt16(clamping: original), uid: uid) }
        if changed { onChange?() }
    }

    func level(uid: String) -> Float {
        monitors[uid].map { Float($0.current) / Float($0.maximum) } ?? 0
    }

    func raw(uid: String) -> Int? {
        monitors[uid].flatMap { $0.state == .ready ? Int($0.current) : nil }
    }

    /// DDC 쓰기가 실패한 모니터에 남아 있는 감쇠. 소프트웨어 믹싱이 이만큼을 빼서 두 번 줄이지 않는다.
    func residual(uid: String) -> Float {
        guard let monitor = monitors[uid], monitor.state == .unavailable, let value = monitor.confirmed else { return 1 }
        return max(0.01, Float(value) / Float(monitor.maximum))
    }

    func set(_ level: Float, uid: String) {
        guard let monitor = monitors[uid], monitor.state == .ready else { return }
        write(UInt16((min(1, max(0, level)) * Float(monitor.maximum)).rounded()), uid: uid)
    }

    private var pendingRestores: [String: Int] {
        get { UserDefaults.standard.dictionary(forKey: Self.restoreKey) as? [String: Int] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: Self.restoreKey) }
    }

    func restore(_ value: Int, uid: String) {
        pendingRestores[uid] = value
        if monitors[uid]?.state == .ready {
            write(UInt16(clamping: value), uid: uid)
        } else {
            resumeRestores()
        }
    }

    /// 아직 되돌리지 못한 모니터를 검사한다. 검사에 성공하면 원래 음량을 쓴다.
    func resumeRestores() {
        for uid in pendingRestores.keys {
            if let device = MultiSpeakerHAL.device(uid: uid) { _ = state(uid: uid, device: device) }
        }
    }

    private func write(_ value: UInt16, uid: String) {
        guard monitors[uid] != nil else { return }
        monitors[uid]?.current = value
        monitors[uid]?.version += 1
        queued[uid] = value
        drain(uid)
    }

    private func drain(_ uid: String) {
        guard !writing.contains(uid), let value = queued.removeValue(forKey: uid),
              let device = MultiSpeakerHAL.device(uid: uid) else { return }
        writing.insert(uid)
        let name = MultiSpeakerHAL.name(of: device)
        queue.async {
            let succeeded = MonitorDDC.service(named: name).map { MonitorDDC.setVolume(value, of: $0) } ?? false
            DispatchQueue.main.async { MainActor.assumeIsolated { self.wrote(value, uid: uid, succeeded: succeeded) } }
        }
    }

    private func wrote(_ value: UInt16, uid: String, succeeded: Bool) {
        writing.remove(uid)
        guard monitors[uid] != nil else { return }
        guard succeeded else {
            queued[uid] = nil
            monitors[uid]?.state = .unavailable
            onChange?()
            return
        }
        monitors[uid]?.confirmed = value
        if pendingRestores[uid] == Int(value) { pendingRestores[uid] = nil }
        drain(uid)
    }

    /// 연결이 해제된 출력은 잊고, 다시 연결되면 새로 검사한다.
    func prune(connected: Set<String>) {
        monitors = monitors.filter { connected.contains($0.key) }
        queued = queued.filter { connected.contains($0.key) }
    }
}
