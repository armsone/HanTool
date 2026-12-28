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

    static func volume() -> Float? {
        guard let device = outputDevice() else { return nil }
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
        var address = outputAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var value = Float32(min(1, max(0, level)))
        guard AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr else { return false }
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
