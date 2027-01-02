import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import SwiftUI
import HTTHTDCore

// MARK: - 동작과 저장 형식

/// 창·시스템 전역 단축키가 실행하는 동작. 선언 순서가 기본 11개의 표시·등록 순서다.
enum WindowShortcutAction: String, Codable, CaseIterable, Identifiable {
    case rightThird, leftTwoThirds, leftQuarter, rightQuarter, maximize, centerTwoThirds, center, nextDisplay, openSettings, lockScreen
    case rightHalf, leftHalf, toggleFullScreen

    var id: String { rawValue }

    var title: String {
        switch self {
        case .rightThird: return "창을 오른쪽 1/3로"
        case .leftTwoThirds: return "창을 왼쪽 2/3로"
        case .leftQuarter: return "창을 왼쪽 1/4로"
        case .rightQuarter: return "창을 오른쪽 1/4로"
        case .maximize: return "창 최대화 (메뉴 막대·Dock 제외)"
        case .centerTwoThirds: return "전체 높이 · 너비 2/3 가운데"
        case .center: return "크기 그대로 가운데"
        case .nextDisplay: return "다음 모니터로 이동"
        case .openSettings: return "시스템 설정 열기"
        case .lockScreen: return "화면 잠금"
        case .rightHalf: return "창을 오른쪽 절반으로"
        case .leftHalf: return "창을 왼쪽 절반으로"
        case .toggleFullScreen: return "전체 화면 전환"
        }
    }

    var defaultKeyCode: UInt32 {
        switch self {
        case .rightThird, .rightHalf, .rightQuarter: return UInt32(kVK_RightArrow)
        case .leftTwoThirds, .leftHalf, .leftQuarter: return UInt32(kVK_LeftArrow)
        case .maximize, .toggleFullScreen: return UInt32(kVK_UpArrow)
        case .centerTwoThirds: return UInt32(kVK_DownArrow)
        case .center: return UInt32(kVK_Space)
        case .nextDisplay: return UInt32(kVK_ANSI_M)
        case .openSettings: return UInt32(kVK_ANSI_S)
        case .lockScreen: return UInt32(kVK_ANSI_Z)
        }
    }

    var defaultModifiers: UInt32 {
        let base = UInt32(controlKey | optionKey | cmdKey)
        switch self {
        case .leftQuarter, .rightQuarter: return UInt32(optionKey | cmdKey)
        case .rightHalf, .leftHalf, .toggleFullScreen: return base | UInt32(shiftKey)
        default: return base
        }
    }
}

/// 단축키를 추가할 때 고르는 대상
enum WindowShortcutTarget: Hashable {
    case window(WindowShortcutAction)
    case command(HTDAddressCommandRef)
}

struct WindowShortcutBinding: Codable, Identifiable, Equatable {
    var id: String
    /// 창·시스템 동작. 주소창 명령 항목이면 nil.
    var action: WindowShortcutAction?
    /// 주소창 저장 명령 참조(영속 ID). 이름은 지워진 항목을 안내할 때만 쓴다.
    var command: HTDAddressCommandRef? = nil
    var commandName: String? = nil
    var keyCode: UInt32
    /// Carbon 수식키 비트(cmdKey·shiftKey·optionKey·controlKey)
    var modifiers: UInt32
    var enabled: Bool
    var isCustom: Bool

    @MainActor var display: String { Self.display(keyCode: keyCode, modifiers: modifiers) }

    func sameKeys(keyCode: UInt32, modifiers: UInt32) -> Bool {
        self.keyCode == keyCode && self.modifiers == modifiers
    }

    @MainActor static func display(keyCode: UInt32, modifiers: UInt32) -> String {
        var text = ""
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        let name = HostTrackpadGestureView.customKeys.first { $0.code == Int(keyCode) }?.name ?? "키 \(keyCode)"
        return text + name
    }
}

// MARK: - 등록 관리

@MainActor
final class WindowShortcutManager: ObservableObject {
    static let shared = WindowShortcutManager()

    struct Status: Equatable {
        let text: String
        let failed: Bool
    }

    private struct Stored: Codable {
        var disabledDefaults: [String]
        var custom: [WindowShortcutBinding]
        /// 주소창 명령 항목. 이전 버전이 창 동작으로 읽지 않도록 따로 둔다.
        var commands: [WindowShortcutBinding]?
    }

    private static let defaultsKey = "windowShortcuts.v1"
    /// GlobalHotKey의 다른 ID(1·4~7)와 겹치지 않는 시작 값
    private static let firstHotKeyID: UInt32 = 100

    @Published private(set) var bindings: [WindowShortcutBinding] = []
    @Published private(set) var statuses: [String: Status] = [:]

    @Published private(set) var commandItems: [HTDAddressCommandItem] = []

    private var commandCancellable: AnyCancellable?
    private var hotKeys: [GlobalHotKey] = []
    private var isStarted = false

    private init() {
        let stored = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        let disabled = Set(stored?.disabledDefaults ?? [])
        bindings = WindowShortcutAction.allCases.map { action in
            WindowShortcutBinding(id: "default.\(action.rawValue)", action: action,
                                  keyCode: action.defaultKeyCode, modifiers: action.defaultModifiers,
                                  enabled: !disabled.contains(action.rawValue), isCustom: false)
        } + (stored?.custom ?? []) + (stored?.commands ?? [])
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        registerAll()
        // 실제 사용 중(켜 둔 기본·사용자 항목) 수를 기준으로 개수만 남긴다.
        let enabled = bindings.filter(\.enabled)
        let failed = enabled.filter { statuses[$0.id]?.failed == true }.count
        NSLog("HanTool window shortcuts registered success=%ld failure=%ld", enabled.count - failed, failed)
    }

    func stop() {
        isStarted = false
        unregisterAll()
    }

    /// 전부 해제한 뒤 다시 등록한다(충돌한 앱의 단축키를 바꾼 뒤에도 사용).
    func reregister() {
        guard isStarted else { return }
        unregisterAll()
        registerAll()
    }

    /// 관리 화면이 열릴 때 저장 명령 목록을 연결한다.
    func refreshCommands() {
        guard let host = connectHost() else { return }
        commandItems = host.addressCommandItems()
        reregister()
    }

    private func connectHost() -> HTDHostExport? {
        guard let host = UnifiedBrowserManager.shared.addressCommandHost() else { return nil }
        if commandCancellable == nil {
            // 편집·삭제가 저장되면 다시 등록해 지워진 명령의 키를 놓는다.
            commandCancellable = host.addressCommandChanges
                .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
                .sink { [weak self] in self?.reregister() }
        }
        return host
    }

    func title(for binding: WindowShortcutBinding) -> String {
        if let action = binding.action { return action.title }
        guard let ref = binding.command else { return "알 수 없는 항목" }
        if let item = commandItems.first(where: { $0.ref == ref }) { return "\(ref.kind.title) · \(item.name)" }
        return "\(ref.kind.title) · \(binding.commandName ?? "") (사용할 수 없음)"
    }

    func setEnabled(_ enabled: Bool, id: String) {
        guard let index = bindings.firstIndex(where: { $0.id == id }) else { return }
        bindings[index].enabled = enabled
        saveAndApply()
    }

    /// 추가하지 못하면 이유를 돌려준다.
    func add(target: WindowShortcutTarget, keyCode: UInt32, modifiers: UInt32) -> String? {
        let display = WindowShortcutBinding.display(keyCode: keyCode, modifiers: modifiers)
        guard modifiers & UInt32(cmdKey | controlKey | optionKey) != 0 else {
            return "⌃ ⌥ ⌘ 중 하나 이상을 선택해 주세요."
        }
        if let owner = Self.reservedOwner(keyCode: keyCode, modifiers: modifiers) {
            return "\(display)은(는) ‘\(owner)’에서 쓰는 조합입니다."
        }
        if let same = bindings.first(where: { $0.sameKeys(keyCode: keyCode, modifiers: modifiers) && ($0.enabled || $0.isCustom) }) {
            return "\(display)은(는) ‘\(title(for: same))’ 항목과 중복됩니다."
        }
        var binding = WindowShortcutBinding(id: UUID().uuidString, keyCode: keyCode,
                                            modifiers: modifiers, enabled: true, isCustom: true)
        switch target {
        case .window(let action):
            binding.action = action
        case .command(let ref):
            guard let item = commandItems.first(where: { $0.ref == ref }) else {
                return "실행할 명령을 다시 골라 주세요."
            }
            binding.command = ref
            binding.commandName = item.name
        }
        bindings.append(binding)
        saveAndApply()
        return nil
    }

    func remove(id: String) {
        bindings.removeAll { $0.id == id && $0.isCustom }
        saveAndApply()
    }

    /// 기본 항목만 모두 켠다. 사용자 항목은 그대로 둔다.
    func restoreDefaults() {
        for index in bindings.indices where !bindings[index].isCustom {
            bindings[index].enabled = true
        }
        saveAndApply()
    }

    private static func reservedOwner(keyCode: UInt32, modifiers: UInt32) -> String? {
        let all = UInt32(cmdKey | controlKey | optionKey | shiftKey)
        let three = UInt32(cmdKey | controlKey | optionKey)
        let shiftCommand = UInt32(cmdKey | shiftKey)
        switch Int(keyCode) {
        case kVK_ANSI_T where modifiers == all: return "화면 번역"
        case kVK_ANSI_T where modifiers == shiftCommand: return "메일 번역 메뉴"
        case kVK_ANSI_D where modifiers == all || modifiers == three: return "라이트/다크 모드 전환"
        case kVK_Escape where modifiers == three: return "트랙패드 잠금 긴급 해제"
        case kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5:
            return modifiers == shiftCommand ? "화면 캡처·녹화" : nil
        default: return nil
        }
    }

    private func saveAndApply() {
        let stored = Stored(disabledDefaults: bindings.filter { !$0.isCustom && !$0.enabled }.compactMap(\.action?.rawValue),
                            custom: bindings.filter { $0.isCustom && $0.command == nil },
                            commands: bindings.filter { $0.command != nil })
        if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        reregister()
    }

    private func unregisterAll() {
        hotKeys.forEach { $0.unregister() }
        hotKeys.removeAll()
        statuses.removeAll()
    }

    private func registerAll() {
        var result: [String: Status] = [:]
        var used: [WindowShortcutBinding] = []
        var nextID = Self.firstHotKeyID
        let needsHost = commandCancellable != nil || bindings.contains { $0.command != nil }
        let host = needsHost ? connectHost() : nil
        commandItems = host?.addressCommandItems() ?? []
        var rowKeys: [String: [String]] = [:]
        for binding in bindings {
            guard binding.enabled else {
                result[binding.id] = Status(text: "꺼짐", failed: false)
                continue
            }
            if let ref = binding.command, !commandItems.contains(where: { $0.ref == ref }) {
                result[binding.id] = Status(text: host == nil
                    ? "브라우저 자료 준비 전이라 등록하지 않았습니다"
                    : "삭제되었거나 꺼진 명령이라 키를 등록하지 않았습니다. 필요 없으면 삭제해 주세요.", failed: true)
                continue
            }
            if let same = used.first(where: { $0.sameKeys(keyCode: binding.keyCode, modifiers: binding.modifiers) }) {
                result[binding.id] = Status(text: "중복: ‘\(title(for: same))’ 항목이 같은 조합을 씁니다", failed: true)
                continue
            }
            used.append(binding)
            let action = binding.action
            let command = binding.command
            let hotKey = GlobalHotKey(keyCode: binding.keyCode, id: nextID, modifiers: binding.modifiers,
                                      display: binding.display) {
                if let action {
                    WindowShortcutPerformer.perform(action)
                } else if let command {
                    WindowShortcutPerformer.perform(command)
                }
            }
            nextID += 1
            hotKey.register()
            if hotKey.isRegistered { hotKeys.append(hotKey) }
            if let command {
                rowKeys[command.rowKey, default: []].append(binding.display + (hotKey.isRegistered ? "" : " (사용 불가)"))
            }
            result[binding.id] = Status(text: hotKey.statusDescription, failed: !hotKey.isRegistered)
        }
        statuses = result
        host?.setAddressShortcutKeys(rowKeys)
    }
}

// MARK: - 실행

/// 좌표 계산은 모두 AX 좌표계(주 디스플레이 왼쪽 위 원점, 아래로 증가)에서 한다.
@MainActor
enum WindowShortcutPerformer {
    private static let fullScreenAttribute = "AXFullScreen"

    static func perform(_ action: WindowShortcutAction) {
        switch action {
        case .openSettings:
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
        case .lockScreen:
            lockScreen()
        default:
            guard let front = NSWorkspace.shared.frontmostApplication else { return }
            if front.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                performOwnWindow(action)
            } else {
                performOtherWindow(action, pid: front.processIdentifier)
            }
        }
    }

    /// 주소창 명령. 누른 수식키가 앱 입력 단계에 섞이지 않도록 손을 뗀 뒤(최대 1.5초) 실행한다.
    static func perform(_ command: HTDAddressCommandRef, attempts: Int = 30) {
        if attempts > 0, !NSEvent.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { perform(command, attempts: attempts - 1) }
            return
        }
        guard let host = UnifiedBrowserManager.shared.addressCommandHost() else { return }
        let error = host.performAddressCommand(command) {
            MailWindowCoordinator.shared.openBrowserMain()
            NSApp.activate(ignoringOtherApps: true)
        }
        if let error { showAlert(title: "단축키 명령을 실행하지 못했습니다", message: error) }
    }

    private typealias LockFunction = @convention(c) () -> Int32

    /// 처음 쓸 때 한 번만 불러와 재사용한다(누를 때마다 dlopen 참조가 쌓이지 않게).
    private static let lockFunction: LockFunction? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(handle, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(symbol, to: LockFunction.self)
    }()

    /// 잠자기·로그아웃 없이 화면만 잠근다(Apple 메뉴 '화면 잠금'과 같은 login 프레임워크 호출).
    private static func lockScreen() {
        if let lockFunction, lockFunction() == 0 { return }
        showAlert(title: "화면을 잠그지 못했습니다", message: "Apple 메뉴의 ‘화면 잠금’(⌃⌘Q)을 사용해 주세요.")
    }

    // MARK: 화면·좌표

    private static var primaryMaxY: CGFloat { NSScreen.screens.first?.frame.maxY ?? 0 }

    /// Cocoa ↔ AX 좌표 변환(양방향 같은 식)
    private static func flipped(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primaryMaxY - rect.maxY, width: rect.width, height: rect.height)
    }

    /// 왼쪽→오른쪽, 위→아래 순서의 화면 목록
    private static var screens: [(full: CGRect, visible: CGRect)] {
        NSScreen.screens
            .map { (full: flipped($0.frame), visible: flipped($0.visibleFrame)) }
            .sorted { ($0.full.minX, $0.full.minY) < ($1.full.minX, $1.full.minY) }
    }

    /// 동작을 적용한 새 창 영역. 할 일이 없으면 nil.
    private static func target(for action: WindowShortcutAction, window: CGRect) -> (frame: CGRect, visible: CGRect)? {
        let all = screens
        func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
        func distance(_ rect: CGRect) -> CGFloat { hypot(rect.midX - window.midX, rect.midY - window.midY) }
        guard let index = all.indices.max(by: { a, b in
            let areaA = area(all[a].full.intersection(window)), areaB = area(all[b].full.intersection(window))
            return areaA != areaB ? areaA < areaB : distance(all[a].full) > distance(all[b].full)
        }) else { return nil }
        let v = all[index].visible

        func column(_ x: CGFloat, _ width: CGFloat) -> CGRect {
            CGRect(x: (v.minX + v.width * x).rounded(), y: v.minY, width: (v.width * width).rounded(), height: v.height)
        }

        switch action {
        case .rightThird: return (column(2.0 / 3, 1.0 / 3), v)
        case .leftTwoThirds: return (column(0, 2.0 / 3), v)
        case .maximize: return (v, v)
        case .centerTwoThirds: return (column(1.0 / 6, 2.0 / 3), v)
        case .rightHalf: return (column(0.5, 0.5), v)
        case .leftHalf: return (column(0, 0.5), v)
        case .leftQuarter: return (column(0, 0.25), v)
        case .rightQuarter: return (column(0.75, 0.25), v)
        case .center:
            let x = max(v.minX, (v.midX - window.width / 2).rounded())
            let y = max(v.minY, (v.midY - window.height / 2).rounded())
            return (CGRect(origin: CGPoint(x: x, y: y), size: window.size), v)
        case .nextDisplay:
            guard all.count > 1 else { return nil }
            let next = all[(index + 1) % all.count].visible
            let size = CGSize(width: min(window.width, next.width), height: min(window.height, next.height))
            /// 남는 공간 안에서의 비율(0~1). 가장자리에 붙은 창은 붙은 채, 가운데 창은 가운데로 옮긴다.
            func ratio(_ offset: CGFloat, _ free: CGFloat) -> CGFloat { free > 0 ? min(1, max(0, offset / free)) : 0 }
            let x = next.minX + ratio(window.minX - v.minX, v.width - window.width) * (next.width - size.width)
            let y = next.minY + ratio(window.minY - v.minY, v.height - window.height) * (next.height - size.height)
            return (CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()), size: size), next)
        case .openSettings, .lockScreen, .toggleFullScreen:
            return nil
        }
    }

    /// 앱이 최소·고정 크기를 지켜 요청보다 커졌을 때 화면 안으로 되돌린 원점
    private static func clamped(_ origin: CGPoint, size: CGSize, in visible: CGRect) -> CGPoint {
        CGPoint(x: max(visible.minX, min(origin.x, visible.maxX - size.width)),
                y: max(visible.minY, min(origin.y, visible.maxY - size.height)))
    }

    // MARK: 한툴 자기 창 (AX 자기 호출 없이 AppKit)

    private static func performOwnWindow(_ action: WindowShortcutAction) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              !(window is NSPanel), window.sheetParent == nil, !window.isMiniaturized else {
            NSSound.beep()
            return
        }
        let resizable = window.styleMask.contains(.resizable)
        if action == .toggleFullScreen {
            if resizable, !window.collectionBehavior.contains(.fullScreenNone) {
                window.toggleFullScreen(nil)
            } else {
                NSSound.beep()
            }
            return
        }
        guard !window.styleMask.contains(.fullScreen),
              let result = target(for: action, window: flipped(window.frame)) else { return }
        var size = window.frame.size
        if resizable {
            size = CGSize(width: max(result.frame.width, window.minSize.width),
                          height: max(result.frame.height, window.minSize.height))
        }
        let origin = clamped(result.frame.origin, size: size, in: result.visible)
        window.setFrame(flipped(CGRect(origin: origin, size: size)), display: true)
    }

    // MARK: 다른 앱 창 (AX)

    private static func performOtherWindow(_ action: WindowShortcutAction, pid: pid_t) {
        guard AXIsProcessTrusted() else {
            showPermissionAlert()
            return
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let value = attribute(app, kAXFocusedWindowAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            NSSound.beep()
            return
        }
        let window = unsafeDowncast(value as AnyObject, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(window, 0.5)
        let isFullScreen = (attribute(window, fullScreenAttribute) as? Bool) == true

        if action == .toggleFullScreen {
            guard isSettable(window, fullScreenAttribute),
                  AXUIElementSetAttributeValue(window, fullScreenAttribute as CFString,
                                               NSNumber(value: !isFullScreen)) == .success else {
                NSSound.beep()
                return
            }
            return
        }

        guard !isFullScreen, isSettable(window, kAXPositionAttribute),
              let position = readPoint(window), let size = readSize(window) else {
            NSSound.beep()
            return
        }
        guard let result = target(for: action, window: CGRect(origin: position, size: size)) else { return }
        let resize = result.frame.size != size && isSettable(window, kAXSizeAttribute)
        // 화면을 옮길 때 이전 화면 크기에 묶이지 않도록 크기 → 위치 → 크기 순으로 적용한다.
        if resize { setSize(window, result.frame.size) }
        setPosition(window, result.frame.origin)
        if resize { setSize(window, result.frame.size) }
        if let actual = readSize(window) {
            let origin = clamped(result.frame.origin, size: actual, in: result.visible)
            if origin != result.frame.origin { setPosition(window, origin) }
        }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func isSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    private static func axValue(_ element: AXUIElement, _ name: String) -> AXValue? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeDowncast(value as AnyObject, to: AXValue.self)
    }

    private static func readPoint(_ window: AXUIElement) -> CGPoint? {
        var result = CGPoint.zero
        guard let value = axValue(window, kAXPositionAttribute), AXValueGetValue(value, .cgPoint, &result) else { return nil }
        return result
    }

    private static func readSize(_ window: AXUIElement) -> CGSize? {
        var result = CGSize.zero
        guard let value = axValue(window, kAXSizeAttribute), AXValueGetValue(value, .cgSize, &result) else { return nil }
        return result
    }

    private static func setPosition(_ window: AXUIElement, _ point: CGPoint) {
        var point = point
        if let value = AXValueCreate(.cgPoint, &point) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
        }
    }

    private static func setSize(_ window: AXUIElement, _ size: CGSize) {
        var size = size
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        }
    }

    // MARK: 안내

    private static func showPermissionAlert() {
        showAlert(title: "손쉬운 사용 권한이 필요합니다",
                  message: "다른 앱의 창을 옮기거나 크기를 바꾸려면 시스템 설정에서 한툴의 손쉬운 사용을 허용해 주세요.",
                  actionTitle: "권한 설정 열기…") {
            InputMateCoordinator.shared.appState.requestAccessibilityAndRetry()
        }
    }

    private static var isShowingAlert = false

    private static func showAlert(title: String, message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        guard !isShowingAlert else { return }
        isShowingAlert = true
        defer { isShowingAlert = false }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let actionTitle { alert.addButton(withTitle: actionTitle) }
        alert.addButton(withTitle: "닫기")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { action?() }
    }
}

// MARK: - 관리 화면 ('제스쳐 › 단축키')

struct WindowShortcutsSection: View {
    @ObservedObject private var manager = WindowShortcutManager.shared
    @State private var newTarget = WindowShortcutTarget.window(.rightThird)
    @State private var editor: HTDAddressEditorKind?
    @State private var newKeyCode = 0
    @State private var useControl = true
    @State private var useOption = true
    @State private var useShift = false
    @State private var useCommand = true
    @State private var addError: String?

    private var newModifiers: UInt32 {
        var result = 0
        if useControl { result |= controlKey }
        if useOption { result |= optionKey }
        if useShift { result |= shiftKey }
        if useCommand { result |= cmdKey }
        return UInt32(result)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(manager.bindings) { binding in
                row(binding)
            }

            Divider()

            HStack(spacing: 8) {
                Picker("동작", selection: $newTarget) {
                    Section("창·시스템") {
                        ForEach(WindowShortcutAction.allCases) { Text($0.title).tag(WindowShortcutTarget.window($0)) }
                    }
                    ForEach(HTDAddressCommandRef.Kind.allCases, id: \.self) { kind in
                        Section(kind.title) {
                            ForEach(manager.commandItems.filter { $0.ref.kind == kind }) { item in
                                Text("\(item.name) — \(kind.title)").tag(WindowShortcutTarget.command(item.ref))
                            }
                        }
                    }
                }
                .labelsHidden()
                .frame(width: 210)
                Toggle("⌃", isOn: $useControl).toggleStyle(.checkbox)
                Toggle("⌥", isOn: $useOption).toggleStyle(.checkbox)
                Toggle("⇧", isOn: $useShift).toggleStyle(.checkbox)
                Toggle("⌘", isOn: $useCommand).toggleStyle(.checkbox)
                Picker("키", selection: $newKeyCode) {
                    ForEach(HostTrackpadGestureView.customKeys, id: \.code) { Text($0.name).tag($0.code) }
                }
                .labelsHidden()
                .frame(width: 90)
                Button("추가") {
                    addError = manager.add(target: newTarget, keyCode: UInt32(newKeyCode), modifiers: newModifiers)
                }
            }
            if let addError {
                Text(addError).font(.callout).foregroundStyle(.httWarn)
            }

            HStack {
                Button("기본값 복원") { manager.restoreDefaults() }
                Button("다시 등록") { manager.reregister() }
                Menu("새 주소창 명령 만들기") {
                    Button("앱 추가…") { editor = .app }
                    Button("폴더 추가…") { editor = .folder }
                    Button("사이트·검색 추가…") { editor = .site }
                }
                .fixedSize()
            }

            Text("다른 앱의 창을 다루려면 손쉬운 사용 권한이 필요합니다. BetterTouchTool 같은 앱이 같은 조합을 쓰면 여기에 ‘사용 중’으로 보여도 그 앱이 먼저 받거나 함께 동작할 수 있습니다. 그럴 때는 한쪽을 직접 꺼 주세요. 한툴은 다른 앱의 설정을 바꾸지 않습니다.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { manager.refreshCommands() }
        .sheet(item: $editor) { kind in
            HTDHostExport.shared.addressCommandEditor(kind) { editor = nil }
        }
    }

    private func row(_ binding: WindowShortcutBinding) -> some View {
        let status = manager.statuses[binding.id]
        return HStack(alignment: .top, spacing: 10) {
            Toggle("\(manager.title(for: binding)) \(binding.display)", isOn: Binding(
                get: { binding.enabled },
                set: { manager.setEnabled($0, id: binding.id) }))
                .labelsHidden()
                .toggleStyle(.checkbox)
            Text(binding.display).font(.body.weight(.semibold)).frame(width: 125, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(manager.title(for: binding) + (binding.isCustom ? " (사용자 추가)" : ""))
                Text("상태: \(status?.text ?? "등록 전")")
                    .font(.caption)
                    .foregroundStyle(status?.failed == true ? AnyShapeStyle(.httWarn) : AnyShapeStyle(.secondary))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if binding.isCustom {
                Button("삭제") { manager.remove(id: binding.id) }
                    .controlSize(.small)
            }
        }
    }
}
