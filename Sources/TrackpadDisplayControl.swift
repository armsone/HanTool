import AppKit
import ColorSync
import CoreGraphics
import Darwin

/// 화면별 밝기. macOS가 밝기 조절을 지원하는 화면은 실제 밝기를, 그 밖의 화면은 감마 표를 낮추는
/// 소프트웨어 감광(백라이트는 그대로)을 쓴다. 감마 변경은 한툴이 종료되면 macOS가 되돌린다.
@MainActor
final class TrackpadDisplayControl {
    struct Display: Identifiable {
        let id: CGDirectDisplayID
        let key: String
        let name: String
        let isMain: Bool
        let hardware: Bool
    }

    /// 가장자리 밀기에서 화면이 완전히 검어지지 않게 남기는 최소 밝기(소프트웨어 감광).
    static let minimumDim: Float = 0.2

    private typealias CanChange = @convention(c) (CGDirectDisplayID) -> Bool
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private var canChange: CanChange?
    private var getBrightness: Get?
    private var setBrightness: SetBrightness?
    private var dimLevels: [CGDirectDisplayID: Float] = [:]
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init() {
        if let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW) {
            canChange = dlsym(handle, "DisplayServicesCanChangeBrightness").map { unsafeBitCast($0, to: CanChange.self) }
            getBrightness = dlsym(handle, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: Get.self) }
            setBrightness = dlsym(handle, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetBrightness.self) }
        }
        // 화면 구성 변경·잠자기 뒤에는 macOS가 감마를 되돌리므로 기억한 감광 값도 버린다.
        for (center, name) in [(NotificationCenter.default, NSApplication.didChangeScreenParametersNotification),
                               (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restore() }
            }
            observers.append((center, token))
        }
    }

    func displays() -> [Display] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.map { describe($0) }
    }

    private func describe(_ id: CGDirectDisplayID) -> Display {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
        let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        let key = uuid.flatMap { CFUUIDCreateString(nil, $0) as String? } ?? String(id)
        var probe: Float = 0
        let hardware = canChange?(id) == true && getBrightness?(id, &probe) == 0 && setBrightness != nil
        return Display(id: id, key: key, name: screen?.localizedName ?? "디스플레이 \(id)",
                       isMain: id == CGMainDisplayID(), hardware: hardware)
    }

    /// 왼쪽은 주 디스플레이, 오른쪽은 (선택한) 확장 디스플레이. 확장이 없으면 양쪽 모두 주 디스플레이.
    func targets(rightSide: Bool, selected: [String]) -> [Display] {
        let all = displays()
        var main = all.filter(\.isMain)
        // 구성이 바뀌는 중이라 목록에 주 디스플레이가 없어도 주 디스플레이를 대상으로 삼는다.
        if main.isEmpty { main = [describe(CGMainDisplayID())] }
        guard rightSide else { return main }
        let extended = all.filter { !$0.isMain }
        if extended.isEmpty { return main }
        let chosen = extended.filter { selected.contains($0.key) }
        // 고른 화면이 지금 하나도 연결돼 있지 않으면 연결된 확장 화면 전체를 쓴다.
        return chosen.isEmpty ? extended : chosen
    }

    func level(of display: Display) -> Float {
        if display.hardware {
            var value: Float = 0
            if getBrightness?(display.id, &value) == 0 { return value }
        }
        return dimLevels[display.id] ?? 1
    }

    /// 저장용 현재값. 읽을 수 없으면 nil이며 100%로 대신하지 않는다.
    /// 밝기 조절을 지원하지 않는 화면은 이 앱이 건 소프트웨어 감광 값(걸지 않았으면 100%)이다.
    func readLevel(of display: Display) -> Float? {
        if display.hardware {
            var value: Float = 0
            guard getBrightness?(display.id, &value) == 0, value.isFinite else { return nil }
            return value
        }
        // 조절을 지원한다는데 읽기에 실패했거나, 내장 화면을 읽을 방법이 없으면 실패다.
        if canChange?(display.id) == true || CGDisplayIsBuiltin(display.id) != 0 { return nil }
        return dimLevels[display.id] ?? 1
    }

    /// 실제로 적용한 값(실패하면 nil). `dimFloor`는 소프트웨어 감광의 하한이며 '밝기 전환'만 5%까지 낮춘다.
    func setLevel(_ level: Float, of display: Display, dimFloor: Float? = nil) -> Float? {
        if display.hardware {
            let value = min(1, max(0, level))
            return setBrightness?(display.id, value) == 0 ? value : nil
        }
        let value = min(1, max(dimFloor ?? Self.minimumDim, level))
        guard CGSetDisplayTransferByFormula(display.id, 0, value, 1, 0, value, 1, 0, value, 1) == .success else { return nil }
        dimLevels[display.id] = value
        return value
    }

    /// 소프트웨어 감광을 모두 해제한다.
    func restore() {
        guard !dimLevels.isEmpty else { return }
        dimLevels.removeAll()
        CGDisplayRestoreColorSyncSettings()
    }
}
