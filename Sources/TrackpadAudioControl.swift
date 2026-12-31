import AudioToolbox
import CoreAudio

/// 기본 출력 장치의 시스템 음량. HDMI처럼 macOS가 음량을 바꿀 수 없는 장치는 nil/false.
enum TrackpadAudioControl {
    private static func outputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    private static func outputAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func usesCoreVolume(_ device: AudioDeviceID) -> Bool {
        MainActor.assumeIsolated { MultiSpeakerController.shared.usesCoreVolume(device) }
    }

    static func volume() -> Float? {
        guard let device = outputDevice() else { return nil }
        // '스피커 동시 재생' 기기는 자체 음량이 없어 동시 재생의 전체 음량을 쓴다. 호출은 모두 메인 스레드.
        if MultiSpeakerHAL.ownedMembers(of: device) != nil {
            // 트랙패드 제스처는 0...1만 다루므로, 증폭 중(100% 초과)은 100%로 알려 아래로 내릴 때 자연스럽게 줄인다.
            return MainActor.assumeIsolated { MultiSpeakerController.shared.groupVolume.map { min(1, $0) } }
        }
        // 음량을 바꿀 수 없는 고정 출력은 모니터 DDC, 안 되면 정밀 믹싱의 소프트웨어 음량을 쓴다.
        if !usesCoreVolume(device) {
            return MainActor.assumeIsolated { MultiSpeakerController.shared.prepareSoftwareVolume() }
        }
        var address = outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue,
              AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    /// 지금의 기본 출력 장치 음소거 상태를 직접 읽어 뒤집는다. 음량값은 건드리지 않는다.
    /// `muted`: 처리 뒤의 상태(읽을 수 없으면 nil). `changed`: 전환에 성공했는지.
    static func toggleMute() -> (muted: Bool?, changed: Bool) {
        guard let device = outputDevice() else { return (nil, false) }
        if MultiSpeakerHAL.ownedMembers(of: device) != nil {
            return MainActor.assumeIsolated { MultiSpeakerController.shared.toggleMute() }
        }
        if !usesCoreVolume(device), !MultiSpeakerHAL.canMute(device) {
            return MainActor.assumeIsolated { MultiSpeakerController.shared.toggleSoftwareMute() }
        }
        var address = outputAddress(kAudioDevicePropertyMute)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectHasProperty(device, &address),
              AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return (nil, false) }
        let muted = value != 0
        var settable: DarwinBoolean = false
        var next: UInt32 = muted ? 0 : 1
        guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue,
              AudioObjectSetPropertyData(device, &address, 0, nil, size, &next) == noErr else { return (muted, false) }
        return (!muted, true)
    }

    /// `unmute`: 음량을 올릴 때만 음소거를 푼다.
    static func setVolume(_ level: Float, unmute: Bool) -> Bool {
        guard let device = outputDevice() else { return false }
        if MultiSpeakerHAL.ownedMembers(of: device) != nil {
            // 저장된 스피커별 비율을 유지한 채 전체 음량만 바꾼다.
            return MainActor.assumeIsolated {
                let controller = MultiSpeakerController.shared
                // 증폭 중에 위로 올리는 제스처가 100%로 낮추지 않게 저장값을 유지한다.
                let target = level >= 1 ? max(level, min(controller.masterVolume, controller.adjustableMaxLevel)) : level
                return controller.setMasterVolume(target, unmute: unmute)
            }
        }
        if !usesCoreVolume(device) {
            return MainActor.assumeIsolated { MultiSpeakerController.shared.setSoftwareVolume(level, unmute: unmute) }
        }
        var address = outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var value = Float32(min(1, max(0, level)))
        guard AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr else {
            MainActor.assumeIsolated { MultiSpeakerController.shared.coreVolumeFailed(device) }
            return false
        }
        if unmute {
            var mute = outputAddress(kAudioDevicePropertyMute)
            var off: UInt32 = 0
            if AudioObjectHasProperty(device, &mute) {
                AudioObjectSetPropertyData(device, &mute, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
            }
        }
        return true
    }
}
