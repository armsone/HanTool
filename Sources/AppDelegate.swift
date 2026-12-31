import AppKit
import HTTThemeCore
import Carbon.HIToolbox
import Combine
import HTTHTDCore
import IOKit
import IOKit.ps
import ServiceManagement
import SwiftUI

private final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private final class MenuActionBox: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func invoke(_ sender: Any?) {
        handler()
    }
}

/// 메뉴 항목 우측에 순수 단축키 모양의 힌트 텍스트("⇧ + ⌘ ⌘")를 표시하는 커스텀 뷰.
/// 기본 메뉴 행(높이 24pt)의 아이콘, 제목, 호버 강조, 클릭/키보드 실행 및 손쉬운 사용(AX)을 온전히 유지하며,
/// 다른 기본 단축키와 동일한 위치(우측 가장자리), 시스템 메뉴 폰트 및 뮤트 색상(tertiaryLabelColor)으로 표시한다.
private final class TrailingHintMenuItemView: NSView {
    private weak var menuItem: NSMenuItem?
    private let titleLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let iconImageView = NSImageView()

    init(menuItem: NSMenuItem, hint: String) {
        self.menuItem = menuItem
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        setupViews(hint: hint)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews(hint: String) {
        wantsLayer = true
        autoresizingMask = [.width]

        iconImageView.imageScaling = .scaleProportionallyDown
        iconImageView.image = menuItem?.image
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconImageView)

        titleLabel.stringValue = menuItem?.title ?? ""
        titleLabel.font = NSFont.menuFont(ofSize: 14)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        hintLabel.stringValue = hint
        hintLabel.font = NSFont.menuFont(ofSize: 14)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.alignment = .right
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        hintLabel.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(hintLabel)

        let hasImage = (menuItem?.image != nil)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),

            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 32),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: hasImage ? 16 : 0),
            iconImageView.heightAnchor.constraint(equalToConstant: hasImage ? 16 : 0),

            titleLabel.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: hasImage ? 6 : 0),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: hintLabel.leadingAnchor, constant: -12),

            hintLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            hintLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    override func draw(_ dirtyRect: NSRect) {
        if let item = menuItem, item.isHighlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            bounds.fill()
            titleLabel.textColor = .selectedMenuItemTextColor
            hintLabel.textColor = .selectedMenuItemTextColor.withAlphaComponent(0.8)
        } else {
            titleLabel.textColor = .labelColor
            hintLabel.textColor = .tertiaryLabelColor
        }
        super.draw(dirtyRect)
    }

    override func mouseUp(with event: NSEvent) {
        guard let item = menuItem, item.isEnabled, let menu = item.menu else { return }
        menu.cancelTracking()
        if let action = item.action {
            NSApp.sendAction(action, to: item.target, from: item)
        }
    }

    override func accessibilityLabel() -> String? {
        if let title = menuItem?.title {
            return "\(title), \(hintLabel.stringValue)"
        }
        return hintLabel.stringValue
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .menuItem
    }

    override func accessibilityPerformPress() -> Bool {
        guard let item = menuItem, item.isEnabled else { return false }
        item.menu?.cancelTracking()
        if let action = item.action {
            _ = NSApp.sendAction(action, to: item.target, from: item)
            return true
        }
        return false
    }
}

private struct MenuBarNetworkRateView: View {
    @ObservedObject private var monitor = NetworkRateMonitor.shared

    var body: some View {
        let upload = NetworkRateMonitor.formatRate(monitor.uploadRate)
        let download = NetworkRateMonitor.formatRate(monitor.downloadRate)

        VStack(alignment: .leading, spacing: 1) {
            rateRow(
                color: .red,
                rate: upload,
                label: "업로드"
            )
            rateRow(
                color: .blue,
                rate: download,
                label: "다운로드"
            )
        }
        .frame(width: 60, height: 22, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Mac 이더넷 및 Wi-Fi 전체 네트워크 속도: 업로드 \(upload.value) \(upload.unit), 다운로드 \(download.value) \(download.unit)"
        )
    }

    private func rateRow(color: Color, rate: (value: String, unit: String), label: String) -> some View {
        HStack(spacing: 3) {
            Circle()
                .fill(color)
                .frame(width: 4.5, height: 4.5)
                .accessibilityHidden(true)

            Text(rate.value)
                .font(.system(size: 8, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundColor(.primary)
                .lineLimit(1)
                .frame(width: 29, alignment: .trailing)

            Text(rate.unit)
                .font(.system(size: 7.5, weight: .regular, design: .monospaced))
                .foregroundColor(rate.unit == "MB/s" ? Color.white : .secondary)
                .lineLimit(1)
                .frame(width: 20, alignment: .leading)
        }
        .accessibilityLabel("\(label): \(rate.value) \(rate.unit)")
    }
}

private enum BatteryChargingInfo {
    static func currentMenuLines() -> [String]? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }

        var internalBattery: [String: Any]?
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else {
                continue
            }
            internalBattery = desc
            break
        }

        guard let battery = internalBattery else {
            return nil
        }

        let percentageText: String
        if let current = battery[kIOPSCurrentCapacityKey] as? Int,
           let maxCap = battery[kIOPSMaxCapacityKey] as? Int,
           maxCap > 0 {
            let pct = min(100, max(0, Int((Double(current) / Double(maxCap) * 100.0).rounded())))
            percentageText = "\(pct)%"
        } else {
            percentageText = "잔량 미상"
        }

        guard (battery[kIOPSIsChargingKey] as? Bool) == true else {
            if (battery[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue {
                return ["배터리 잔량 \(percentageText) · 전원 연결됨"]
            }

            let remainingMinutes: Int?
            if let minutes = battery[kIOPSTimeToEmptyKey] as? Int, minutes > 0 {
                remainingMinutes = minutes
            } else {
                let estimateSeconds = IOPSGetTimeRemainingEstimate()
                if estimateSeconds.isFinite, estimateSeconds > 0 {
                    remainingMinutes = max(1, Int((estimateSeconds / 60.0).rounded()))
                } else {
                    remainingMinutes = nil
                }
            }

            let remainingText: String
            if let minutes = remainingMinutes {
                let hours = minutes / 60
                let mins = minutes % 60
                if hours > 0 && mins > 0 {
                    remainingText = "약 \(hours)시간 \(mins)분 남음"
                } else if hours > 0 {
                    remainingText = "약 \(hours)시간 남음"
                } else {
                    remainingText = "약 \(mins)분 남음"
                }
            } else {
                remainingText = "계산 중"
            }

            return ["배터리 잔량 \(percentageText) · \(remainingText)"]
        }

        let timeText: String
        if let minutes = battery[kIOPSTimeToFullChargeKey] as? Int, minutes > 0 {
            let hours = minutes / 60
            let mins = minutes % 60
            if hours > 0 && mins > 0 {
                timeText = "완충까지 \(hours)시간 \(mins)분"
            } else if hours > 0 {
                timeText = "완충까지 \(hours)시간"
            } else {
                timeText = "완충까지 \(mins)분"
            }
        } else {
            timeText = "완충까지 계산 중"
        }

        var powerParts: [String] = []
        if let adapter = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any],
           let adapterWatts = adapter[kIOPSPowerAdapterWattsKey] as? Int,
           adapterWatts > 0 {
            powerParts.append("어댑터 \(adapterWatts)W")
        }
        if let batteryWatts = readBatteryChargingWatts() {
            powerParts.append(String(format: "배터리 충전 %.1fW", batteryWatts))
        }
        let powerText = powerParts.isEmpty ? "공급 전력 미상" : powerParts.joined(separator: " · ")

        return [
            "배터리 충전 중 · \(percentageText) · \(timeText)",
            "공급 전력: \(powerText)"
        ]
    }

    private static func readBatteryChargingWatts() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }

        guard let voltageNumber = IORegistryEntryCreateCFProperty(service, "Voltage" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber,
              let amperageNumber = (IORegistryEntryCreateCFProperty(service, "InstantAmperage" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)
                ?? (IORegistryEntryCreateCFProperty(service, "Amperage" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber) else {
            return nil
        }

        let voltageMV = voltageNumber.doubleValue
        let amperageMA = Double(amperageNumber.int64Value)
        guard voltageMV > 0, amperageMA > 0 else { return nil }
        return (voltageMV / 1000.0) * (amperageMA / 1000.0)
    }
}

/// Finder 표시 옵션. 현재 사용자의 ~/Library 숨김 속성과 Finder의 AppleShowAllFiles만 다룬다.
private enum FinderVisibility {
    private static let finderDomain = "com.apple.finder" as CFString
    private static let showAllKey = "AppleShowAllFiles" as CFString

    private static var libraryPath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library").path
    }

    /// 읽지 못하면 nil. 매번 새 URL로 읽어 캐시된 값을 쓰지 않는다.
    static var isLibraryVisible: Bool? {
        let url = URL(fileURLWithPath: libraryPath)
        guard let hidden = try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden else { return nil }
        return !hidden
    }

    /// ~/Library 자체의 UF_HIDDEN만 바꾸고 다른 플래그는 그대로 둔다(하위 항목은 건드리지 않음). 실패하면 이유를 돌려준다.
    static func setLibraryVisible(_ visible: Bool) -> String? {
        var status = stat()
        guard lstat(libraryPath, &status) == 0 else { return String(cString: strerror(errno)) }
        let hiddenFlag = UInt32(UF_HIDDEN)
        let flags = visible ? status.st_flags & ~hiddenFlag : status.st_flags | hiddenFlag
        guard lchflags(libraryPath, flags) == 0 else { return String(cString: strerror(errno)) }
        guard isLibraryVisible == visible else {
            return "숨김 속성을 바꿨지만 폴더의 표시 상태가 달라지지 않았습니다. Finder에서 홈 폴더의 '보기 옵션'을 확인해 주세요."
        }
        return nil
    }

    static var showsHiddenFiles: Bool {
        CFPreferencesAppSynchronize(finderDomain)
        let value = CFPreferencesCopyAppValue(showAllKey, finderDomain)
        if let text = value as? String { return (text as NSString).boolValue }
        return (value as? NSNumber)?.boolValue ?? false
    }

    static func setShowsHiddenFiles(_ shows: Bool) -> String? {
        CFPreferencesSetAppValue(showAllKey, shows ? kCFBooleanTrue : kCFBooleanFalse, finderDomain)
        guard CFPreferencesAppSynchronize(finderDomain), showsHiddenFiles == shows else {
            return "Finder 설정을 저장하지 못했습니다."
        }
        return nil
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, ObservableObject {
    private var overlay: OverlayPanelController!
    private let viewModel = AppViewModel()
    private let loginItem = LoginItemManager()
    private let updater = UpdaterManager()
    private let keepAwake = KeepAwakeController()
    private var hotKey: GlobalHotKey?
    private var appearanceHotKey: GlobalHotKey?
    private static let appearanceIncludeShiftDefaultsKey = "appearanceHotKeyIncludeShift"
    @Published private(set) var appearanceIncludeShift: Bool = (UserDefaults.standard.object(forKey: "appearanceHotKeyIncludeShift") as? Bool) ?? true
    @Published private(set) var appearanceShortcutError: String?

    var appearanceDisplayString: String {
        appearanceIncludeShift ? "⇧⌃⌥⌘D" : "⌃⌥⌘D"
    }

    /// '제스쳐 › 단축키'에 보여 주는 전역 단축키의 지금 등록 상태.
    var globalShortcuts: [(keys: String, title: String, status: String)] {
        [(GlobalHotKey.displayString, "투명 캡처 영역 번역", hotKey?.statusDescription ?? "등록 전"),
         (appearanceDisplayString, "macOS 라이트/다크 모드 전환", appearanceHotKey?.statusDescription ?? "등록 전")]
        + HanCaptureShortcuts.shared.diagnosticItems
    }
    private var statusItem: NSStatusItem?
    private var networkRateStatusItem: NSStatusItem?
    private var cachedNormalMenuBarIcon: NSImage?
    private var cachedLockedMenuBarIcon: NSImage?
    private var mainStatusMenu: NSMenu?
    private var networkRateMenu: NSMenu?
    private var networkRateCancellables = Set<AnyCancellable>()
    private var hostCommandCancellables = Set<AnyCancellable>()
    private var trackpadLockCancellable: AnyCancellable?
    private var isStatusMenuOpen = false
    private var relaunchAfterQuitRequested = false

    private var duplicateLaunchTarget: NSRunningApplication?
    private var duplicateLaunchExit: DispatchWorkItem?
    private var launchFinished = false
    private var duplicateURLForwarded = false
    private var duplicateForwardedURLs: Set<String> = []
    private var launchedWithOpenURL = false
    private var pendingWebAppRequests: [WebAppHosting.Request] = []
    private var lastWebAppRequest = Date.distantPast

    private func handleWebApp(_ request: WebAppHosting.Request) {
        if request.opens {
            lastWebAppRequest = Date()
            showDockIconForBrowser()
        }
        UnifiedBrowserManager.shared.handleWebApp(request)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let ownURL = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        duplicateLaunchTarget = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated &&
                $0.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() == ownURL }
            .min { $0.processIdentifier < $1.processIdentifier }

        if duplicateLaunchTarget == nil {
            BrowserDoubleTapShortcut.shared.start()
        }
    }
    private func finishDuplicateLaunch() {
        duplicateLaunchExit?.cancel()
        relaunchAfterQuitRequested = false
        NSApp.terminate(nil)
    }

    private func forwardDuplicateURLs(_ urls: [URL]) {
        guard let target = duplicateLaunchTarget, !target.isTerminated else { return }
        let webApps = urls.filter { WebAppHosting.request(from: $0) != nil }.prefix(10)
        let valid = (EmbeddedBrowser.forwardableWebURLs(urls) + webApps).filter {
            !duplicateForwardedURLs.contains($0.absoluteString)
        }
        let files = urls.filter { $0.isFileURL && !duplicateForwardedURLs.contains($0.absoluteString) }.prefix(1)
        guard !valid.isEmpty || !files.isEmpty else { return }
        do {
            for url in valid {
                let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass),
                    eventID: AEEventID(kAEGetURL),
                    targetDescriptor: NSAppleEventDescriptor(processIdentifier: target.processIdentifier),
                    returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                event.setParam(NSAppleEventDescriptor(string: url.absoluteString), forKeyword: AEKeyword(keyDirectObject))
                _ = try event.sendEvent(options: .waitForReply, timeout: 5)
                duplicateForwardedURLs.insert(url.absoluteString)
            }
            if !files.isEmpty {
                let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                    eventID: AEEventID(kAEOpenDocuments),
                    targetDescriptor: NSAppleEventDescriptor(processIdentifier: target.processIdentifier),
                    returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                let items = NSAppleEventDescriptor.list()
                for (index, url) in files.enumerated() {
                    items.insert(NSAppleEventDescriptor(fileURL: url), at: index + 1)
                }
                event.setParam(items, forKeyword: AEKeyword(keyDirectObject))
                _ = try event.sendEvent(options: .waitForReply, timeout: 5)
                for url in files { duplicateForwardedURLs.insert(url.absoluteString) }
            }
            duplicateURLForwarded = true
        } catch {
            // No URL or account data in diagnostics.
            NSLog("HanTool URL handoff failed status=%ld", (error as NSError).code)
        }
        if launchFinished { finishDuplicateLaunch() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchFinished = true
        if let target = duplicateLaunchTarget {
            let argumentURLs = CommandLine.arguments.dropFirst().compactMap { arg -> URL? in
                if let url = URL(string: arg), url.scheme != nil { return url }
                let path = NSString(string: arg).expandingTildeInPath
                if FileManager.default.fileExists(atPath: path) {
                    return URL(fileURLWithPath: path)
                }
                return nil
            }
            if !argumentURLs.isEmpty { forwardDuplicateURLs(argumentURLs) }
            if duplicateURLForwarded { finishDuplicateLaunch(); return }
            target.activate(options: [])
            // The initial OS URL event can follow didFinishLaunching. The
            // secondary stays store/UI-free and exits as soon as it is forwarded.
            let exit = DispatchWorkItem { [weak self] in self?.finishDuplicateLaunch() }
            duplicateLaunchExit = exit
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: exit)
            return
        }

        // 기존 설치 여부는 마이그레이션·로그인 항목 등록 등이 저장 흔적을 쓰기 전에 판정한다.
        FirstRunSetupCoordinator.shared.captureInitialInstallationStateIfNeeded(loginItem: loginItem)

        // 이전 실행이 남긴 '스피커 동시 재생' 기기만 정리한다(자동으로 켜지는 않는다).
        MultiSpeakerController.shared.recoverLeftover()
        // 키보드 음량·음소거 키를 선택한 스피커에 적용한다(새 권한은 요청하지 않는다).
        MultiSpeakerController.shared.startMediaKeys()

        InputDelayDiagnostics.shared.start()
        BundledFonts.registerIfNeeded()
        // 스크롤되는 모든 한툴 창의 마우스 제스쳐(이 앱의 이벤트만, 추가 권한 없음)
        ScrollGestureCenter.shared.install()
        // 원화 환산 환율(번역과 별도): 저장 환율을 읽고, 연결 상태·앱 활성화를 지켜보며 뒤에서 갱신한다.
        ExchangeRateStore.shared.start()
        applyBundleIcon()
        buildMainMenu()

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = NSSize(width: 660, height: 400)
        let initialRegion = NSRect(
            x: screenFrame.midX - size.width / 2,
            y: screenFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        ).integral
        overlay = OverlayPanelController(initialFrame: initialRegion, viewModel: viewModel)
        viewModel.attach(overlay: overlay)
        overlay.onWillHide = { [weak self] in
            self?.viewModel.windowWillHide()
            // 캡처 모드가 끝나면 원래의 작업 창 포커스/가시성 상태를 복원한다.
            MailWindowCoordinator.shared.captureModeDidEnd()
            self?.refreshHostCommandsIfNeeded()
        }
        viewModel.onHideRequested = { [weak self] in self?.overlay.hide() }
        // 작업 창과 캡처 영역의 상태를 코디네이터가 조회·제어할 수 있게 연결한다.
        MailWindowCoordinator.shared.isCaptureVisible = { [weak self] in self?.overlay.isVisible ?? false }
        MailWindowCoordinator.shared.hideCapture = { [weak self] in self?.overlay.hide() }
        // 작업 창 안의 AI·웹 번역 화면을 보여 주는 동안만 캡처 영역을 취소 없이 내렸다가(진행 중 화면 번역 유지) 끝나면 되돌린다.
        MailWindowCoordinator.shared.concealCapture = { [weak self] in self?.overlay.hide(notifyOnHide: false) }
        MailWindowCoordinator.shared.resumeCapture = { [weak self] in self?.overlay.show(activate: true) }
        // 사용자가 다른 곳으로 이동하거나 창을 닫아 임시 숨김 중이던 캡처를 포기할 때: 숨김 규칙대로 진행 중 화면 번역만 취소한다.
        MailWindowCoordinator.shared.cancelCaptureWork = { [weak self] in self?.viewModel.windowWillHide() }

        buildStatusItem()
        // 계정 테마 통로는 작업 창이나 서버 현황을 처음 열 때 만든다(백그라운드 시작만으로는 웹 화면을 불러오지 않는다).
        HTTThemeCenter.shared.transportProvider = { UnifiedBrowserManager.shared.accountThemeTransport() }
        // 서버 현황(CCMB) 모듈 초기화 및 활성화 시 시작 (한툴 버튼 좌측에 밀착 생성)
        CCMBIntegration.shared.setup(updater: updater, loginItem: loginItem)
        CCMBIntegration.shared.startIfEnabled()
        buildNetworkRateStatusItem()

        let hotKey = GlobalHotKey { [weak self] in self?.showOverlay() }
        hotKey.register()
        self.hotKey = hotKey
        if !hotKey.isRegistered {
            viewModel.status = .error(hotKey.statusDescription)
        }

        // macOS 전체 라이트↔다크 모드 전환 전역 단축키(⇧⌃⌥⌘D 또는 ⌃⌥⌘D). 시스템 현재 상태 기준으로 매 누름마다 전환한다.
        let includeShift = appearanceIncludeShift
        let appearanceHotKey = GlobalHotKey(keyCode: UInt32(kVK_ANSI_D),
                                            id: GlobalHotKey.appearanceHotKeyID,
                                            modifiers: appearanceModifiers(includeShift: includeShift),
                                            display: appearanceDisplayString) { [weak self] in
            self?.toggleSystemAppearance()
        }
        appearanceHotKey.register()
        self.appearanceHotKey = appearanceHotKey
        if !appearanceHotKey.isRegistered, case .idle = viewModel.status {
            viewModel.status = .error(appearanceHotKey.statusDescription)
        }

        // 창·시스템 전역 단축키(⌃⌥⌘ 조합과 사용자 추가 항목)
        WindowShortcutManager.shared.start()

        // 화면 캡처·녹화 전역 단축키(⇧⌘3 / ⇧⌘4 / ⇧⌘5) 등록 (Carbon 우선, 충돌 시 제한된 이벤트 탭)
        HanCaptureShortcuts.shared.start()

        // 보조키 더블탭 감시는 willFinishLaunching에서 정식 프로세스 판별 즉시 시작됨 (중복 등록 방지)
        // 클립보드 히스토리 및 단축키(Shift 유지 + Command 2회 탭) 감시 시작
        ClipboardHistoryStore.shared.start()
        ClipboardHistoryShortcut.shared.start()
        // 오프라인 받아쓰기(기본 켜짐, 사용자가 끈 설정 보존): 켜져 있을 때만 🌐/Fn 두 번 탭 감시를 등록
        HandyDictationController.shared.start()

        // 메일 번역: Mail › 서비스 메뉴, Mail 위 번역 버튼(기본 켜짐)
        MailWindowCoordinator.shared.start()

        // InputMate 수명주기 시작 (이전은 Coordinator에서 관리)
        InputMateCoordinator.shared.start()
        // 트랙패드 가장자리 조작(기본 꺼짐): 입력 도우미의 터치 감시를 함께 쓴다
        TrackpadEdgeController.shared.start()
        // Mac 관리(BTN) 활성화 시 수명주기 시작
        BTNIntegration.shared.startIfEnabled()

        DockVisibilityStore.shared.applyInitial()
        loginItem.applyInitialDefaultIfNeeded()
        loginItem.refreshMenuStatus()
        // 깨어남 시 꺼진 한툴을 여는 일은 WakeHelper가 맡는다. 실행 중인 앱은 탭·작업 보존을 위해 종료하지 않는다.
        WakeLaunchManager().applyInitialDefaultIfNeeded()
        updater.start()
        // 브라우저 번역 엔진 연결(허용했거나 브라우저 도우미가 실행한 경우에만 연다)
        BrowserIntegration.shared.applicationDidLaunch()
        UnifiedBrowserManager.shared.restoreTorrentWatchFolderIfEnabled()
        writeDiagnostics()
        setupHostCommandBridge()

        // 예전에 설치한 웹 앱의 실행기를 새 것으로 바꾼다(뒤에서, 실행 중인 앱은 종료 후).
        WebAppHosting.startRunnerUpgrades()
        let webAppLaunch = CommandLine.arguments.contains(WebAppHosting.launchArgument) || !pendingWebAppRequests.isEmpty
        pendingWebAppRequests.forEach(handleWebApp)
        pendingWebAppRequests = []
        // 웹 앱이 한툴을 켠 경우에는 그 전용 창만 연다(브라우저 주 창은 열지 않는다).
        if webAppLaunch { return }

        // 콜드 유저 론칭(Dock/Finder/수동 실행):
        // - 새 사용자의 첫 직접 실행(자동 실행/URL·파일 열기/기존 설치 제외)이면 초기 설정을 브라우저보다 먼저 표시한다.
        // - 그 외에는 브라우저 메인 창을 열고 Dock 아이콘을 표시한다.
        // 로그인 항목·잠자기 헬퍼·브라우저 도우미 백그라운드 시작 시에는 메뉴 막대 전용으로 유지한다.
        // 예외: 권한 단계에서 macOS가 종료 후 다시 연 실행은 '기본 실행'이 아닐 수 있어, 초기 설정만 복구한다.
        let isBackground = isBackgroundOrLoginLaunch(notification: notification)
        if isBackground, FirstRunSetupCoordinator.shared.permissionsProgress != nil,
           FirstRunSetupCoordinator.shared.shouldAutoPresentOnFirstLaunch,
           !isExplicitBackgroundLaunch(), !isLoginOrServiceItemLaunch(), !isURLOrDocumentLaunch() {
            showDockIconForBrowser()
            FirstRunSetupCoordinator.shared.presentForAutomaticFirstRun { [weak self] in
                self?.showDockIconForBrowser()
                MailWindowCoordinator.shared.openBrowserMain()
            }
        } else if !isBackground {
            showDockIconForBrowser()
            if !isURLOrDocumentLaunch(), FirstRunSetupCoordinator.shared.shouldAutoPresentOnFirstLaunch {
                FirstRunSetupCoordinator.shared.presentForAutomaticFirstRun { [weak self] in
                    self?.showDockIconForBrowser()
                    MailWindowCoordinator.shared.openBrowserMain()
                }
            } else {
                MailWindowCoordinator.shared.openBrowserMain()
            }
        }
    }

    /// 업데이트 설치가 예약된 상태에서 HTT 안의 브라우저 다운로드나 작업이 진행 중이면 종료를 멈춘다.
    /// Sparkle은 앱이 종료되는 순간(applicationWillTerminate 이후) 설치를 시작하므로, 그 전인 이 단계에서만 막을 수 있다.
    /// 진행 중인 작업은 자동으로 종료하지 않으며, 작업이 끝나면 정상 종료·설치된다.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isSystemTerminationRequest() {
            relaunchAfterQuitRequested = false
            return HanCaptureStudio.shared.applicationShouldTerminate()
        }
        if updater.consumeRelaunchRequest() {
            UnifiedBrowserManager.shared.holdBrowserSession()
        }
        guard updater.hasPendingInstall, EmbeddedBrowser.isEmbeddedRunning() else {
            let reply = HanCaptureStudio.shared.applicationShouldTerminate()
            if reply == .terminateCancel {
                relaunchAfterQuitRequested = false
            }
            return reply
        }
        relaunchAfterQuitRequested = false
        let alert = NSAlert()
        alert.messageText = "한툴 브라우저 작업을 먼저 완료해 주세요"
        alert.informativeText = "업데이트 설치가 예약되어 있어, 한툴을 종료하면 실행 중인 브라우저 다운로드나 작업이 중단될 수 있습니다. 진행 중인 작업이 끝나면 한툴을 다시 종료해 주세요. 브라우저는 자동으로 종료하지 않습니다."
        alert.addButton(withTitle: "확인")
        alert.runModal()
        return .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let target = duplicateLaunchTarget {
            target.activate(options: [])
            finishDuplicateLaunch()
            return false
        }
        let mouseLoc = NSEvent.mouseLocation
        let screenMaxY = NSScreen.main?.visibleFrame.maxY ?? 0
        let inMenuBar = mouseLoc.y >= screenMaxY

        // 메뉴바 버튼을 클릭 중이거나 메뉴가 열려 있는 중에는 브라우저를 앞으로 띄워 메뉴를 닫지 않는다.
        if isStatusMenuOpen || statusItem?.button?.isHighlighted == true || networkRateStatusItem?.button?.isHighlighted == true {
            return false
        }
        if inMenuBar {
            return false
        }
        if let event = NSApp.currentEvent, (event.type == .leftMouseDown || event.type == .leftMouseUp) {
            if let window = event.window, window.className.contains("StatusBar") {
                return false
            }
        }
        // 캡처 스튜디오를 띄우거나 캡처 결과의 포커스를 되찾는 중에는 이 활성화가
        // 사용자가 Dock을 클릭한 것으로 오인될 수 있다. 이 전환 중에는 본창을 다시
        // 열지 않고 스튜디오가 앞에 남도록 한다. (일반 Dock 클릭은 아래에서 그대로 열린다.)
        if HanCaptureStudio.shared.isCaptureUIActive {
            return false
        }
        // 웹 앱 요청으로 활성화된 경우에는 브라우저 주 창을 덧붙여 열지 않는다.
        if Date().timeIntervalSince(lastWebAppRequest) < 1.5 { return false }
        showDockIconForBrowser()
        if FirstRunSetupCoordinator.shared.shouldAutoPresentOnFirstLaunch {
            FirstRunSetupCoordinator.shared.presentForAutomaticFirstRun { [weak self] in
                self?.showDockIconForBrowser()
                MailWindowCoordinator.shared.openBrowserMain()
            }
            return true
        }
        MailWindowCoordinator.shared.openBrowserMain()
        return true
    }

    /// .eml·이미지·HTML·토렌트 파일 열기(Finder '다음으로 열기', Dock 아이콘으로 끌어놓기)
    func application(_ application: NSApplication, open urls: [URL]) {
        if duplicateLaunchTarget != nil {
            forwardDuplicateURLs(urls)
            return
        }
        if !urls.isEmpty {
            launchedWithOpenURL = true
        }
        for request in urls.prefix(10).compactMap(WebAppHosting.request(from:)) {
            if launchFinished { handleWebApp(request) } else { pendingWebAppRequests.append(request) }
        }
        let documentURLs = urls.filter { $0.scheme?.lowercased() != WebAppHosting.scheme }
        // .torrent 파일 분기: 토렌트 다운로드 전용 페이지(다운로드 > 토렌트)로 연결하고 메일 번역으로 오인식되지 않게 차단
        let torrentURLs = documentURLs.filter { $0.isFileURL && $0.pathExtension.lowercased() == "torrent" }
        if !torrentURLs.isEmpty {
            showDownloads()
            let hostAppModel = HTDHostExport.shared.appModel
            TorrentPeerDownloadSession.shared.bind(appModel: hostAppModel)
            TorrentPeerDownloadSession.shared.enqueue(
                torrentURLs: torrentURLs,
                destinationFolder: hostAppModel.destinationFolder
            )
            UnifiedNavigationModel.shared.selectDownloadTab(
                .torrent,
                appModel: hostAppModel,
                clearTool: HTDHostExport.shared.clearHostedTool
            )
        }

        // http/https 주소 및 .html/.htm 파일은 브라우저로 넘기고, 번역 문서(메일/이미지)는 기존 동작을 그대로 유지한다.
        let nonTorrentURLs = documentURLs.filter { !($0.isFileURL && $0.pathExtension.lowercased() == "torrent") }
        let browserURLs = EmbeddedBrowser.forwardableURLs(nonTorrentURLs)
        if !browserURLs.isEmpty {
            showDockIconForBrowser()
            EmbeddedBrowser.open(urls: browserURLs)
        }
        if let url = nonTorrentURLs.first(where: { $0.isFileURL && EmbeddedBrowser.forwardableHTMLFileURL($0) == nil }) {
            AppModel.shared.open(url: url)
            AppModel.shared.showMainWindow()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        let shouldRelaunch = relaunchAfterQuitRequested
        relaunchAfterQuitRequested = false
        HanCaptureStudio.shared.applicationWillTerminate()
        if duplicateLaunchTarget != nil {
            duplicateLaunchExit?.cancel()
            return
        }
        keepAwake.shutdown()
        SpeakerTestPlayer.shared.stop()
        MultiSpeakerController.shared.stop()
        // 어떤 탭·웹 보기도 해제하기 전에 저장한다(상태 메뉴 종료·로그아웃·재시동·업데이트 설치).
        UnifiedBrowserManager.shared.saveBrowserSession()
        WebAppHosting.hostWillTerminate()
        BrowserDoubleTapShortcut.shared.stop()
        ClipboardHistoryShortcut.shared.stop()
        HandyDictationController.shared.stop()
        ClipboardHistoryStore.shared.stop()
        MailWindowCoordinator.shared.prepareForTermination()
        TrackpadEdgeController.shared.stop()
        InputMateCoordinator.shared.stop()
        BTNIntegration.shared.stop()
        CCMBIntegration.shared.stop()
        BrowserIntegration.shared.applicationWillTerminate()
        UnifiedBrowserManager.shared.shutdown()
        viewModel.stop()
        AppModel.shared.closeDocument()
        hotKey?.unregister()
        appearanceHotKey?.unregister()
        HanCaptureShortcuts.shared.stop()
        WindowShortcutManager.shared.stop()
        overlay.stopMonitoring()
        overlay.hide()
        if shouldRelaunch {
            launchCurrentBundleAfterExit()
        }
    }

    // MARK: - 아이콘

    /// Info.plist의 CFBundleIconFile(AppIcon.icns)과 같은 리소스를 Dock 아이콘에도 명시적으로 적용한다.
    private func applyBundleIcon() {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = image
        }
    }

    /// 앱 아이콘 전체를 메뉴 막대 크기(20pt)로 축소한 이미지.
    /// 기존의 8.5% 모서리 크롭을 제거하여 앱 아이콘 본래의 둥근 모서리 실루엣과 투명 여백을 그대로 보존한다.
    private func menuBarIconImage(isLocked: Bool = false) -> NSImage? {
        if isLocked {
            if let cachedLockedMenuBarIcon { return cachedLockedMenuBarIcon }
            guard let baseIcon = menuBarIconImage(isLocked: false) else { return nil }
            let lockedIcon = renderLockedMenuBarIcon(from: baseIcon)
            cachedLockedMenuBarIcon = lockedIcon
            return lockedIcon
        }

        if let cachedNormalMenuBarIcon { return cachedNormalMenuBarIcon }
        guard let icon = NSApp.applicationIconImage else { return nil }
        let size = NSSize(width: 20, height: 20)
        let sourceRect = NSRect(origin: .zero, size: icon.size)
        let image = NSImage(size: size)
        image.lockFocus()
        icon.draw(in: NSRect(origin: .zero, size: size), from: sourceRect, operation: .sourceOver, fraction: 1)
        image.unlockFocus()
        image.isTemplate = false
        cachedNormalMenuBarIcon = image
        return image
    }

    /// 트랙패드가 실제로 잠겨있을 때 기존 메뉴 막대 아이콘의 흰색 및 안티앨리어싱된 밝은 테두리 부분을 빨간색으로 변환하여 캐시한다.
    private func renderLockedMenuBarIcon(from baseImage: NSImage) -> NSImage {
        let size = baseImage.size
        guard let tiffData = baseImage.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let cgImage = bitmap.cgImage else {
            return baseImage
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return baseImage }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let contextData = context.data else {
            return baseImage
        }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixelData = contextData.bindMemory(to: UInt8.self, capacity: height * bytesPerRow)

        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * bytesPerRow) + (x * bytesPerPixel)
                let r = Double(pixelData[offset])
                let g = Double(pixelData[offset + 1])
                let b = Double(pixelData[offset + 2])
                let a = Double(pixelData[offset + 3])

                guard a > 0 else { continue }

                // 비곱셈화(un-premultiply)된 원본 색상 채널 비율 추정
                let normR = r / a
                let normG = g / a
                let normB = b / a

                let maxC = max(normR, max(normG, normB))
                let minC = min(normR, min(normG, normB))
                let diff = maxC - minC

                // 흰색 및 밝은 무채색 테두리: 채도가 매우 낮고 밝기가 높은 픽셀 감지
                let isWhitish = (diff < 0.18) && (minC > 0.65)
                if isWhitish {
                    // 흰색 부분을 빨간색(R=1.0, G=0.0, B=0.0)으로 전환 (premultiplied: R=a, G=0, B=0)
                    pixelData[offset] = pixelData[offset + 3]
                    pixelData[offset + 1] = 0
                    pixelData[offset + 2] = 0
                }
            }
        }

        guard let outputCGImage = context.makeImage() else { return baseImage }
        let resultImage = NSImage(cgImage: outputCGImage, size: size)
        resultImage.isTemplate = false
        return resultImage
    }

    // MARK: - 창 표시/숨김

    /// 화면 번역 캡처 모드 시작: 작업 창과 탭 가시성을 유지하면서 캡처 오버레이를 띄운다.
    @objc func showOverlay() {
        MailWindowCoordinator.shared.willBeginCaptureMode()
        overlay.show(activate: true)
    }

    @objc func toggleOverlay() {
        if overlay.isVisible {
            overlay.hide()
        } else {
            showOverlay()
        }
    }

    @objc func hideOverlay() {
        overlay.hide()
    }

    @objc private func performPrimaryAction() {
        if !overlay.isVisible { showOverlay() }
        viewModel.performPrimaryAction()
    }

    // MARK: - 메뉴 막대 상태 항목

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            // 메뉴 막대 아이콘은 SF Symbol 대신 기존 디자인된 앱 아이콘을 그대로 축소해 쓴다(원본 색 유지).
            button.image = menuBarIconImage()
            button.imagePosition = .imageOnly
            // 20pt 아이콘이 버튼 안쪽 여백 때문에 자동 축소되지 않게 원래 크기로 그린다.
            button.imageScaling = .scaleNone
            button.toolTip = "한툴 (화면 \(GlobalHotKey.displayString))"
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])

            // '화면 켜 두기' 작동 테두리. 아이콘 이미지(트랙패드 잠금 표시 포함)와 별개로 버튼 위에 겹친다.
            let ring = KeepAwakeRingView(frame: button.bounds)
            ring.autoresizingMask = [.width, .height]
            button.addSubview(ring)
            keepAwake.onAssertionStateChange = { [weak ring] active in ring?.setActive(active) }
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        mainStatusMenu = menu
        statusItem = item
        setupTrackpadLockObservation()
    }

    private var isExplicitlyPopulatingStatusMenu = false

    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        guard let menu = mainStatusMenu else { return }
        // 실제 우클릭만 빠른 켜기/해제. 접근성 누르기에 남아 있는 지난 이벤트는 제외하고 메뉴를 연다.
        if let event = NSApp.currentEvent, event.type == .rightMouseUp,
           ProcessInfo.processInfo.systemUptime - event.timestamp < 1 {
            if let failure = keepAwake.quickToggle() {
                showStatusMenuAlert("화면 켜 두기를 바꾸지 못했습니다", failure)
            }
            return
        }
        isExplicitlyPopulatingStatusMenu = true
        menuNeedsUpdate(menu)
        isExplicitlyPopulatingStatusMenu = false
        sender.isHighlighted = true

        // 1. Header of popup overlaps bottom of macOS top menu bar:
        // Anchor on clicked button window's screen, below the full menu bar bottom (screen.visibleFrame.maxY when visible;
        // also account for status button bottom when bar auto-hidden; no main screen constant),
        // with a small 2pt visual gap plus AppKit's measured 6pt adjustment to popup top.
        // Convert properly via window/view coordinates, keep horizontal alignment to icon, left/right/accessibility.
        let buttonScreen = sender.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let buttonFrameInScreen = sender.window?.convertToScreen(sender.convert(sender.bounds, to: nil))
            ?? NSRect(origin: NSEvent.mouseLocation, size: sender.bounds.size)
        let menuBarBottomY: CGFloat
        if let screen = buttonScreen {
            // When menu bar is visible, screen.visibleFrame.maxY marks its bottom edge.
            // If the menu bar is auto-hidden (or in special notch states where visibleFrame.maxY == frame.maxY),
            // fall back to the status button's bottom edge so it doesn't pop up into screen top.
            if screen.visibleFrame.maxY < screen.frame.maxY {
                menuBarBottomY = min(screen.visibleFrame.maxY, buttonFrameInScreen.minY)
            } else {
                menuBarBottomY = buttonFrameInScreen.minY
            }
        } else {
            menuBarBottomY = buttonFrameInScreen.minY
        }

        // Target screen Y: 2pt gap below menu bar bottom, minus 6pt AppKit measured adjustment to popup top.
        let targetScreenY = menuBarBottomY - 2.0 - 6.0
        let targetWindowPoint = sender.window?.convertFromScreen(NSRect(x: buttonFrameInScreen.minX, y: targetScreenY, width: 0, height: 0)).origin
            ?? NSPoint(x: buttonFrameInScreen.minX, y: targetScreenY)
        let targetViewPoint = sender.convert(targetWindowPoint, from: nil)

        let anchorPoint = NSPoint(
            x: sender.bounds.minX,
            y: targetViewPoint.y
        )
        menu.popUp(positioning: nil, at: anchorPoint, in: sender)
        sender.isHighlighted = false
    }

    private func setupTrackpadLockObservation() {
        // Pre-warm the locked menu bar icon outside the keyboard event handler
        _ = menuBarIconImage(isLocked: true)

        trackpadLockCancellable = InputMateCoordinator.shared.appState.$isLocked
            .receive(on: RunLoop.main)
            .sink { [weak self] isLocked in
                self?.updateMenuBarIconForTrackpadLock(isLocked: isLocked)
            }
    }

    private func updateMenuBarIconForTrackpadLock(isLocked: Bool) {
        guard let button = statusItem?.button else { return }
        button.image = menuBarIconImage(isLocked: isLocked)
    }

    private func buildNetworkRateStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: 60)
        if let button = item.button {
            button.imagePosition = .noImage
            button.title = ""
            let hosting = PassthroughHostingView(rootView: MenuBarNetworkRateView())
            hosting.frame = NSRect(x: 0, y: 0, width: 60, height: 22)
            hosting.autoresizingMask = [.width, .height]
            button.addSubview(hosting)
            button.toolTip = "네트워크 전송률 (Mac 이더넷/Wi-Fi 전체 합산, VPN 제외)"
            button.target = self
            button.action = #selector(handleNetworkRateClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        let rateMenu = NSMenu()
        rateMenu.delegate = self
        rateMenu.autoenablesItems = false
        networkRateMenu = rateMenu
        networkRateStatusItem = item

        NetworkRateMonitor.shared.start()
        setupNetworkRateObservation()
        updateNetworkRateVisibility(location: NetworkRateDisplayStore.shared.location)
    }

    @objc private func handleNetworkRateClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) == true) {
            if let menu = networkRateMenu {
                sender.isHighlighted = true
                networkRateStatusItem?.popUpMenu(menu)
                sender.isHighlighted = false
            }
        } else {
            openSpeedTest()
        }
    }

    @objc private func openSpeedTest() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        let nav = UnifiedNavigationModel.shared
        nav.openSpeedTest(
            appModel: HTDHostExport.shared.appModel,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    private func setupNetworkRateObservation() {
        NetworkRateDisplayStore.shared.$location
            .receive(on: DispatchQueue.main)
            .sink { [weak self] location in
                self?.updateNetworkRateVisibility(location: location)
            }
            .store(in: &networkRateCancellables)
    }

    private func updateNetworkRateVisibility(location: NetworkRateDisplayLocation) {
        guard let item = networkRateStatusItem else { return }
        switch location {
        case .menuBar:
            item.length = 60
            item.isVisible = true
        case .appTop:
            item.length = 0
            item.isVisible = false
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if menu === mainStatusMenu || menu === networkRateMenu {
            isStatusMenuOpen = true
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === mainStatusMenu || menu === networkRateMenu {
            isStatusMenuOpen = false
        }
    }

    /// 메뉴를 열 때마다 현재 상태(창 표시, 주 버튼, 로그인 항목, 업데이트)로 다시 만든다.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === mainStatusMenu || menu === networkRateMenu else { return }
        if menu === mainStatusMenu && isStatusMenuOpen && !isExplicitlyPopulatingStatusMenu { return }
        loginItem.refreshMenuStatus()
        menu.removeAllItems()

        // 1. 헤더 (앱 이름 & 버전)
        menu.addItem(headerItem())
        menu.addItem(.separator())
        if menu === mainStatusMenu {
            populateMainStatusMenu(menu)
            return
        }

        // 2. 한브라 사이드바 9개 목적지를 1단계(최상위 행)에 순서대로 직접 나열 (이동 서브메뉴 없음)
        // 브라우저, 다운로드, 플래너, 번역, 입력 도우미, Mac 관리, USB 드라이브, 서버 현황, 클립보드
        menu.addItem(item("브라우저", #selector(showHome), symbol: "globe"))

        menu.addItem(item("다운로드", #selector(showDownloads), symbol: "arrow.down.circle"))
        menu.addItem(item("플래너", #selector(showPlanner), symbol: "checklist"))
        menu.addItem(item("번역", #selector(showTranslation), symbol: "character.book.closed"))
        menu.addItem(item("입력 도우미", #selector(showInputHelper), symbol: "keyboard"))
        menu.addItem(item("Mac 관리", #selector(showMacManagement), symbol: "desktopcomputer"))
        menu.addItem(item("USB 드라이브", #selector(showCleanUSB), symbol: "externaldrive"))
        menu.addItem(item("서버 현황", #selector(showServerStatus), symbol: "chart.bar.xaxis"))

        let navClipboard = item("클립보드", #selector(showClipboardHistory), symbol: "doc.on.clipboard")
        navClipboard.view = TrailingHintMenuItemView(menuItem: navClipboard, hint: "⇧ + ⌘ ⌘")
        menu.addItem(navClipboard)
        menu.addItem(.separator())

        // 3~5. 번역·도구 / 설정·진단·업데이트 / 종료 (사이드바와 동일 팩토리 공유)
        let sections = buildHostCommandSections()
        HTDHostExport.shared.applyHostCommandSections(sections)
        populateMenu(menu, with: sections)
    }

    /// 메인 아이콘 전용 간결한 메뉴. 창 사이드바·다른 아이콘 메뉴가 쓰는 공용 명령은 바꾸지 않는다.
    private func populateMainStatusMenu(_ menu: NSMenu) {
        menu.addItem(keepAwake.makeMenuItem())
        let library = item("사용자 라이브러리 보기", #selector(toggleUserLibraryVisibility))
        if let visible = FinderVisibility.isLibraryVisible {
            library.state = visible ? .on : .off
        } else {
            library.state = .mixed
        }
        menu.addItem(library)
        let hiddenFiles = item("숨김 파일 보기", #selector(toggleShowHiddenFiles))
        hiddenFiles.state = FinderVisibility.showsHiddenFiles ? .on : .off
        menu.addItem(hiddenFiles)
        menu.addItem(MultiSpeakerController.shared.makeMenuItem(onSettings: {
            SpeakerWindowController.shared.show()
        }, onFailure: { [weak self] failure in
            self?.showStatusMenuAlert("스피커", failure)
        }))
        menu.addItem(.separator())
        menu.addItem(item("한툴 열기", #selector(openHanToolWindow), symbol: "macwindow"))
        menu.addItem(.separator())

        let sections = buildHostCommandSections()
        HTDHostExport.shared.applyHostCommandSections(sections)
        populateMenu(menu, with: mainStatusMenuSections(from: sections))

        if let chargingLines = BatteryChargingInfo.currentMenuLines() {
            menu.addItem(.separator())
            for line in chargingLines {
                menu.addItem(info(line))
            }
        }
    }

    /// 즉시 쓰는 동작, 진행 중 취소·종료, 상태·경고, 종료만 남긴다. 빈 묶음과 앞머리 구분선은 뺀다.
    private func mainStatusMenuSections(from sections: [HTDHostCommandSection]) -> [HTDHostCommandSection] {
        let overlayVisible = overlay.isVisible
        let externalRunning = viewModel.isExternalRunning
        return sections.compactMap { section -> HTDHostCommandSection? in
            var items = section.items.filter { command in
                switch command.id {
                case "tools.screenCaptureToggle": return overlayVisible // '번역 종료'
                case "tools.primaryAction": return externalRunning // 'AI 번역 취소'
                case "tools.translateMail", "tools.dictationModel", "app.settings", "app.defaultBrowser",
                     "app.diagnostics": return false
                default: return true
                }
            }
            if let first = items.first, case .separator = first.kind {
                items.removeFirst()
            }
            guard !items.isEmpty else { return nil }
            return HTDHostCommandSection(id: section.id, title: section.title,
                                         systemImage: section.systemImage, items: items)
        }
    }

    /// 보던 창·탭·섹션을 그대로 두고 한툴 창을 앞으로 가져온다.
    @objc private func openHanToolWindow() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.presentWorkbenchPreservingSelection()
    }

    // MARK: - Finder 표시 옵션

    @objc private func toggleUserLibraryVisibility() {
        guard let visible = FinderVisibility.isLibraryVisible else {
            showStatusMenuAlert("사용자 라이브러리 상태를 읽지 못했습니다", "값을 바꾸지 않았습니다.")
            return
        }
        if let failure = FinderVisibility.setLibraryVisible(!visible) {
            showStatusMenuAlert("사용자 라이브러리 표시를 바꾸지 못했습니다", failure)
        }
    }

    @objc private func toggleShowHiddenFiles() {
        if let failure = FinderVisibility.setShowsHiddenFiles(!FinderVisibility.showsHiddenFiles) {
            showStatusMenuAlert("숨김 파일 표시를 바꾸지 못했습니다", failure)
            return
        }
        showStatusMenuAlert("숨김 파일 설정을 저장했습니다",
                            "Finder에 바로 반영되지 않으면, 작업 중인 파일 복사·이동이 끝난 뒤 Option 키를 누른 채 Dock의 Finder 아이콘을 우클릭해 '다시 열기'를 선택해 주세요.")
    }

    private func showStatusMenuAlert(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "확인")
        alert.runModal()
    }

    private func setupHostCommandBridge() {
        HandyDictationController.shared.onMenuStateChanged = { [weak self] in
            self?.refreshHostCommandsIfNeeded()
        }
        viewModel.statusPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshHostCommandsIfNeeded() }
            .store(in: &hostCommandCancellables)
        HTDHostExport.shared.hostCommandsProvider = { [weak self] in
            self?.buildHostCommandSections() ?? []
        }
        refreshHostCommandsIfNeeded()

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                let diagnosticsActivity: InputDelayDiagnostics.Activity = .activation
                let diagnosticsStart = InputDelayDiagnostics.shared.begin(diagnosticsActivity)
                defer { InputDelayDiagnostics.shared.end(diagnosticsActivity, diagnosticsStart) }
                self?.refreshHostCommandsIfNeeded()
                // 시스템 설정에서 승인하고 돌아왔을 때 실제 로그인 항목 상태를 다시 읽는다.
                self?.loginItem.refreshMenuStatus { [weak self] in
                    self?.refreshHostCommandsIfNeeded()
                }
            }
            .store(in: &hostCommandCancellables)

        InputMateCoordinator.shared.appState.$isLocked
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshHostCommandsIfNeeded()
            }
            .store(in: &hostCommandCancellables)
    }

    private func refreshHostCommandsIfNeeded() {
        HTDHostExport.shared.refreshHostCommands()
    }

    private func buildHostCommandSections() -> [HTDHostCommandSection] {
        // 3. 번역 실행/상태/취소 명령 (사이드바에서는 번역 그룹 하위에, 메뉴 막대에서는 첫 묶음으로 표시)
        let overlayVisible = overlay.isVisible
        var translationItems: [HTDHostCommandItem] = [
            HTDHostCommandItem(
                id: "tools.screenCaptureToggle",
                title: overlayVisible ? "번역 종료" : "화면 번역",
                systemImage: "text.viewfinder",
                toolTip: overlayVisible ? "화면 번역 캡처를 끝낸다" : "화면 번역 캡처를 시작한다",
                shortcutHint: overlayVisible ? nil : GlobalHotKey.displayString,
                keyEquivalent: overlayVisible ? "" : GlobalHotKey.screenKeyEquivalent,
                keyEquivalentModifierMask: overlayVisible ? [] : GlobalHotKey.screenModifierMask,
                perform: { [weak self] in self?.toggleOverlay() }
            )
        ]

        if viewModel.isExternalRunning {
            translationItems.append(HTDHostCommandItem(
                id: "tools.primaryAction",
                title: "AI 번역 취소",
                systemImage: "xmark.circle",
                isEnabled: true,
                perform: { [weak self] in self?.cancelExternalTranslation() }
            ))
        } else if viewModel.isProcessing {
            translationItems.append(HTDHostCommandItem(
                id: "tools.primaryAction",
                title: "번역 중…",
                systemImage: "camera.viewfinder",
                isEnabled: false
            ))
        } else {
            let title = (viewModel.primaryAction == .showOriginal) ? "원문보기" : "영역 선택"
            translationItems.append(HTDHostCommandItem(
                id: "tools.primaryAction",
                title: title,
                systemImage: viewModel.primaryAction.systemImage,
                isEnabled: true,
                perform: { [weak self] in self?.performPrimaryAction() }
            ))
        }

        if viewModel.status != .idle {
            translationItems.append(HTDHostCommandItem(
                id: "tools.status",
                title: viewModel.status.koreanText,
                isEnabled: false,
                kind: .info
            ))
        }

        translationItems.append(HTDHostCommandItem(
            id: "tools.translateMail",
            title: "메일 번역",
            systemImage: "envelope",
            toolTip: "Mail에서 선택한 메일을 바로 번역한다",
            perform: { [weak self] in self?.translateSelectedMail() }
        ))

        // 캡처·받아쓰기 묶음(번역 실행 묶음과 분리된 "tools" 섹션)
        var toolItems: [HTDHostCommandItem] = []

        // 스튜디오 열기(창만 열고 캡처는 바로 실행하지 않음)와 바로 실행 항목(전체 화면, 영역·창, 녹화 선택)을 한 하위 메뉴에 평탄하게 둔다.
        var captureChildren: [HTDHostCommandItem] = [
            HTDHostCommandItem(
                id: "tools.captureStudio",
                title: "스튜디오 열기",
                systemImage: "camera.viewfinder",
                toolTip: "화면 캡처·녹화 스튜디오 창만 연다",
                perform: { [weak self] in self?.openCaptureStudio() }
            ),
            HTDHostCommandItem(id: "tools.captureStudio.separator", title: "", isEnabled: false, kind: .separator)
        ]
        captureChildren.append(contentsOf: buildQuickCaptureCommandItems())
        toolItems.append(HTDHostCommandItem(
            id: "tools.quickCapture",
            title: "캡처·녹화",
            systemImage: "camera.shutter.button",
            kind: .submenu(captureChildren)
        ))

        let dictation = HandyDictationController.shared
        toolItems.append(HTDHostCommandItem(
            id: "tools.dictation",
            title: dictation.menuTitle,
            systemImage: "mic",
            isToggle: true,
            isChecked: dictation.menuIsOn,
            perform: { [weak self] in self?.toggleHandyDictation() }
        ))

        toolItems.append(HTDHostCommandItem(
            id: "tools.dictationModel",
            title: "받아쓰기 모델",
            systemImage: "slider.horizontal.3",
            toolTip: "음성 받아쓰기에 쓸 모델과 언어를 고릅니다. 용량 제한(1GB) 때문에 Whisper 모델은 한 번에 하나만 저장되며, TinyASR는 함께 저장됩니다.",
            kind: .submenu(buildDictationModelCommandItems())
        ))

        if dictation.lastTranscript != nil {
            toolItems.append(HTDHostCommandItem(
                id: "tools.copyDictation",
                title: "마지막 받아쓰기 복사",
                systemImage: "doc.on.doc",
                perform: { [weak self] in self?.copyHandyDictation() }
            ))
        }

        // 4. 상태 / 설정 / 진단 / 경고 / 업데이트 + 5. 종료
        var appItems: [HTDHostCommandItem] = [
            HTDHostCommandItem(
                id: "app.settings",
                title: "설정…",
                systemImage: "gearshape",
                toolTip: "지금 열린 메뉴의 설정을 연다",
                shortcutHint: "⌘,",
                keyEquivalent: ",",
                keyEquivalentModifierMask: .command,
                perform: { [weak self] in self?.showSettings() }
            ),
            HTDHostCommandItem(
                id: "app.defaultBrowser",
                title: "한툴을 기본 브라우저로 설정",
                systemImage: "globe",
                perform: { [weak self] in self?.setAsDefaultBrowser() }
            ),
            HTDHostCommandItem(
                id: "app.diagnostics",
                title: "권한·연결",
                systemImage: "info.circle",
                kind: .submenu(buildDiagnosticsCommandItems())
            )
        ]

        if let warning = actionNeededWarningCommandItem() {
            appItems.append(warning)
        }

        appItems.append(HTDHostCommandItem(
            id: "app.checkUpdates",
            title: "업데이트 확인",
            systemImage: "arrow.down.circle",
            perform: { [weak self] in self?.checkForUpdates() }
        ))

        appItems.append(HTDHostCommandItem(
            id: "app.quitSeparator",
            title: "",
            isEnabled: false,
            kind: .separator
        ))

        appItems.append(HTDHostCommandItem(
            id: "app.quit",
            title: "종료",
            systemImage: "power",
            perform: { [weak self] in self?.terminateHanTool(nil) }
        ))

        appItems.append(HTDHostCommandItem(
            id: "app.restart",
            title: "다시 시작",
            systemImage: "arrow.clockwise",
            perform: { [weak self] in self?.restartHanTool(nil) }
        ))

        return [
            HTDHostCommandSection(
                id: "translationActions",
                title: "번역",
                systemImage: "wand.and.stars",
                items: translationItems
            ),
            HTDHostCommandSection(
                id: "tools",
                title: "캡처·받아쓰기",
                systemImage: "camera.viewfinder",
                items: toolItems
            ),
            HTDHostCommandSection(
                id: "app",
                title: "앱 설정",
                systemImage: "gearshape",
                items: appItems
            )
        ]
    }

    /// 받아쓰기 모델·언어 하위 메뉴(상태 막대 메뉴와 Hanbra 왼쪽 사이드바가 같은 항목을 쓴다). 체크 표시는 현재 선택이다.
    private func buildDictationModelCommandItems() -> [HTDHostCommandItem] {
        let dictation = HandyDictationController.shared
        let selected = dictation.selectedModel
        let selectedLanguage = dictation.selectedLanguage
        let canChange = dictation.canChangeModel
        var items: [HTDHostCommandItem] = [
            HTDHostCommandItem(id: "tools.dictationModel.header", title: "음성 인식 모델", isEnabled: false, kind: .info)
        ]
        for model in HandyDictationModel.allCases {
            let installed = dictation.isModelInstalled(model)
            items.append(HTDHostCommandItem(
                id: "tools.dictationModel.\(model.rawValue)",
                title: "\(model.koreanName) · \(model.sizeLabel)\(installed ? " · 설치됨" : "")",
                toolTip: model.detail + (canChange ? "" : " (녹음·변환·내려받기 중에는 바꿀 수 없습니다)"),
                isEnabled: canChange,
                isChecked: model == selected,
                perform: { HandyDictationController.shared.selectModel(model) }
            ))
        }
        items.append(HTDHostCommandItem(id: "tools.dictationLanguage.separator", title: "", isEnabled: false, kind: .separator))
        items.append(HTDHostCommandItem(id: "tools.dictationLanguage.header", title: "음성 인식 언어", isEnabled: false, kind: .info))
        for language in HandyDictationLanguage.allCases {
            items.append(HTDHostCommandItem(
                id: "tools.dictationLanguage.\(language.rawValue)",
                title: language.koreanName,
                toolTip: selected.isTinyASR ? "TinyASR는 한국어 전용입니다. Whisper 모델의 언어 설정은 그대로 보관됩니다." : nil,
                isEnabled: !selected.isTinyASR,
                isChecked: language == (selected.isTinyASR ? .korean : selectedLanguage),
                perform: { HandyDictationController.shared.selectLanguage(language) }
            ))
        }
        return items
    }

    private func populateMenu(_ menu: NSMenu, with sections: [HTDHostCommandSection]) {
        for (index, section) in sections.enumerated() {
            if index > 0 {
                menu.addItem(.separator())
            }
            for command in section.items {
                menu.addItem(makeMenuItem(from: command))
            }
        }
    }

    private func makeMenuItem(from command: HTDHostCommandItem) -> NSMenuItem {
        switch command.kind {
        case .separator:
            return .separator()
        case .info:
            return info(command.title)
        case .submenu(let children):
            let menuItem = item(command.title, nil, symbol: command.systemImage)
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for child in children {
                submenu.addItem(makeMenuItem(from: child))
            }
            menuItem.submenu = submenu
            return menuItem
        case .action:
            let menuItem: NSMenuItem
            if let perform = command.perform {
                let box = MenuActionBox(perform)
                menuItem = item(command.title, #selector(MenuActionBox.invoke(_:)), target: box, symbol: command.systemImage)
                menuItem.representedObject = box
            } else {
                menuItem = item(command.title, nil, symbol: command.systemImage)
            }
            menuItem.isEnabled = command.isEnabled
            menuItem.state = command.isChecked ? .on : .off
            menuItem.toolTip = command.toolTip
            if !command.keyEquivalent.isEmpty {
                applyKeyEquivalent(menuItem, command.keyEquivalent, command.keyEquivalentModifierMask)
            }
            return menuItem
        }
    }

    /// 앱 아이콘·이름·버전을 보여주는 비활성 머리글 행
    private func headerItem() -> NSMenuItem {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let title = version.isEmpty ? "한툴" : "한툴 v\(version)"
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        if let icon = NSApp.applicationIconImage {
            let resized = NSImage(size: NSSize(width: 18, height: 18))
            resized.lockFocus()
            icon.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            resized.unlockFocus()
            header.image = resized
            if #available(macOS 27.0, *) {
                header.preferredImageVisibility = .visible
            }
        }
        return header
    }

    /// 실패·조치 필요 상태만 눈에 띄게 올린다(정상일 때는 표시하지 않는다).
    private func actionNeededWarningCommandItem() -> HTDHostCommandItem? {
        let hotKeyFailed = hotKey?.isRegistered == false
        let loginNeedsApproval = loginItem.menuStatus == .requiresApproval
        let inputNeedsAccessibility = InputMateCoordinator.shared.settings.preferences.isEnabled &&
            InputMateCoordinator.shared.appState.serviceStatus == .needsAccessibility
        guard hotKeyFailed || loginNeedsApproval || inputNeedsAccessibility else { return nil }

        if inputNeedsAccessibility {
            return HTDHostCommandItem(
                id: "app.warning.accessibility",
                title: "입력 도우미를 쓰려면 손쉬운 사용 권한이 필요합니다",
                systemImage: "exclamationmark.triangle",
                isEnabled: true,
                isWarning: true,
                perform: { [weak self] in self?.openAccessibilitySettings() }
            )
        }

        let text = hotKeyFailed
            ? "일부 단축키를 켜지 못했습니다. 기능별 상태 보기에서 확인해 주세요"
            : "로그인 항목을 쓰려면 시스템 설정에서 허용해 주세요"
        return HTDHostCommandItem(
            id: "app.warning.status",
            title: text,
            systemImage: "exclamationmark.triangle",
            isEnabled: !hotKeyFailed,
            isWarning: true,
            perform: hotKeyFailed ? nil : { [weak self] in self?.openLoginItemsSettings() }
        )
    }

    private func hotKeyDiagnosticItem(id: String, titlePrefix: String, hotKey: GlobalHotKey?) -> HTDHostCommandItem {
        let isRegistered = hotKey?.isRegistered == true
        let isFailed = hotKey?.isRegistered == false && hotKey?.lastOSStatus != nil
        let badge = isRegistered ? "등록됨" : (isFailed ? "등록 실패" : "등록 전")
        return HTDHostCommandItem(
            id: id,
            title: "\(titlePrefix): \(hotKey?.statusDescription ?? "없음")",
            shortcutHint: badge,
            isEnabled: false,
            isChecked: isRegistered,
            isWarning: isFailed,
            kind: .info
        )
    }

    /// 단축키 등록, 로그인 항목, 업데이트의 세부 진단 텍스트(평상시 숨겨둠)
    private func buildDiagnosticsCommandItems() -> [HTDHostCommandItem] {
        var items: [HTDHostCommandItem] = [
            hotKeyDiagnosticItem(id: "diag.hotKey", titlePrefix: "화면 번역 단축키", hotKey: hotKey)
        ]
        for (index, captureStatus) in HanCaptureShortcuts.shared.statuses.enumerated() {
            let title = captureStatus.isAvailable
                ? captureStatus.userStatusDescription
                : "\(captureStatus.action.title) 단축키(\(captureStatus.action.keyDisplay)): \(captureStatus.userStatusDescription)"
            items.append(HTDHostCommandItem(
                id: "diag.captureShortcut.\(index)",
                title: title,
                isEnabled: false,
                isChecked: captureStatus.isAvailable,
                isWarning: !captureStatus.isAvailable,
                kind: .info
            ))
        }
        items.append(HTDHostCommandItem(id: "diag.sep1", title: "", isEnabled: false, kind: .separator))
        let loginRequiresApproval = loginItem.menuStatus == .requiresApproval
        let loginHasError = loginItem.lastError != nil && loginItem.menuStatus != .enabled
        let loginBadge: String
        if loginRequiresApproval {
            loginBadge = "승인 필요"
        } else if loginHasError {
            loginBadge = "오류"
        } else if loginItem.menuStatus == .enabled {
            loginBadge = "켜짐"
        } else if loginItem.menuStatus == .notRegistered {
            loginBadge = "꺼짐"
        } else {
            loginBadge = "확인됨"
        }
        let loginDetail: String
        if loginHasError {
            loginDetail = loginItem.userFailureReason ?? "등록하지 못했습니다. 구체적인 원인은 확인되지 않았습니다."
        } else if loginRequiresApproval {
            loginDetail = "시스템 설정에서 한툴 허용이 필요합니다."
        } else if loginItem.menuStatus == .notRegistered {
            loginDetail = loginItem.isInstalledInApplications
                ? "로그인해도 한툴이 자동으로 시작되지 않습니다."
                : "응용 프로그램 폴더로 옮겨야 켤 수 있습니다."
        } else {
            loginDetail = loginItem.menuStatusDescription
        }
        items.append(HTDHostCommandItem(
            id: "diag.loginItem",
            title: "로그인 항목: \(loginDetail)",
            shortcutHint: loginBadge,
            isEnabled: false,
            isChecked: !loginRequiresApproval && !loginHasError && loginItem.menuStatus == .enabled,
            isWarning: loginRequiresApproval || loginHasError,
            kind: .info
        ))
        // 스위치: 사용자가 누를 때만 기존 등록/해제 경로를 실행한다(화면 진입·상태 갱신으로는 바꾸지 않는다).
        items.append(HTDHostCommandItem(
            id: "diag.loginItemToggle",
            title: "로그인 항목",
            isEnabled: loginItem.isInstalledInApplications,
            isToggle: true,
            isChecked: loginItem.menuStatus == .enabled,
            perform: { [weak self] in self?.toggleLoginItemByUserClick() }
        ))
        if loginRequiresApproval {
            items.append(HTDHostCommandItem(
                id: "diag.loginItemSettings",
                title: "Mac 승인 설정 열기",
                perform: { [weak self] in self?.openLoginItemsSettings() }
            ))
        }
        items.append(HTDHostCommandItem(id: "diag.sep2", title: "", isEnabled: false, kind: .separator))
        let inputNeedsAccessibility = InputMateCoordinator.shared.appState.serviceStatus == .needsAccessibility
        let inputStatus = InputMateCoordinator.shared.appState.serviceStatus
        let inputBadge: String
        switch inputStatus {
        case .off: inputBadge = "꺼짐"
        case .ready: inputBadge = "준비됨"
        case .needsAccessibility: inputBadge = "권한 필요"
        case .unavailable: inputBadge = "사용 불가"
        }
        items.append(HTDHostCommandItem(
            id: "diag.inputMate",
            title: "입력 도우미: \(InputMateCoordinator.shared.appState.statusText)",
            shortcutHint: inputBadge,
            isEnabled: false,
            isChecked: inputStatus == .ready,
            isWarning: inputNeedsAccessibility,
            kind: .info
        ))
        if case .needsAccessibility = InputMateCoordinator.shared.appState.serviceStatus {
            items.append(HTDHostCommandItem(
                id: "diag.accessibilitySettings",
                title: "손쉬운 사용 권한 열기…",
                perform: { [weak self] in self?.openAccessibilitySettings() }
            ))
        }
        items.append(HTDHostCommandItem(id: "diag.sep3", title: "", isEnabled: false, kind: .separator))
        let btn = BTNIntegration.shared
        let macOff = !btn.isManagementEnabled && !btn.hasMigrationError
        items.append(HTDHostCommandItem(
            id: "diag.macManagement",
            title: macOff
                ? "Mac 관리: Mac 점검·관리를 쓰지 않는 상태입니다."
                : "Mac 관리: \(btn.statusSummary)",
            shortcutHint: String(btn.statusSummary.components(separatedBy: " · ").first ?? "확인 중"),
            isEnabled: false,
            isChecked: btn.isRuntimeActive,
            isWarning: btn.hasMigrationError,
            kind: .info
        ))
        if macOff {
            // 사용자가 누를 때만 기존 Mac 관리 사용 설정을 켠다. 정리 기능은 따로 켜지 않는다.
            items.append(HTDHostCommandItem(
                id: "diag.macManagementEnable",
                title: "Mac 관리 켜기",
                perform: {
                    BTNIntegration.shared.isManagementEnabled = true
                }
            ))
        } else if btn.hasMigrationError {
            let alreadyOn = btn.isManagementEnabled
            items.append(HTDHostCommandItem(
                id: "diag.macManagementEnable",
                title: alreadyOn ? "다시 시도" : "Mac 관리 켜기",
                perform: {
                    if alreadyOn {
                        BTNIntegration.shared.startIfEnabled()
                    } else {
                        BTNIntegration.shared.isManagementEnabled = true
                    }
                }
            ))
        }
        items.append(HTDHostCommandItem(id: "diag.sep4", title: "", isEnabled: false, kind: .separator))
        items.append(HTDHostCommandItem(
            id: "diag.updater",
            title: "업데이트: \(updater.lastCheckResult ?? updater.statusDescription)",
            shortcutHint: updater.isAvailable ? "사용 가능" : "사용 불가",
            isEnabled: updater.isAvailable,
            isChecked: updater.isAvailable,
            isWarning: false,
            kind: .info
        ))
        items.append(HTDHostCommandItem(
            id: "diag.autoUpdate",
            title: "자동 업데이트",
            isEnabled: updater.isAvailable,
            isToggle: true,
            isChecked: updater.automaticallyUpdates,
            perform: { [weak self] in self?.toggleAutomaticUpdates() }
        ))
        return items
    }

    private func item(_ title: String, _ action: Selector?, target: AnyObject? = nil, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = action == nil ? nil : (target ?? self)
        item.isEnabled = true
        if let symbol {
            item.image = symbolImage(symbol)
            if #available(macOS 27.0, *) {
                item.preferredImageVisibility = .visible
            }
        }
        return item
    }

    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func symbolImage(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        image?.isTemplate = true
        return image
    }

    /// 명령에 지정된 키 조합을 메뉴에도 그대로 보여준다(실제 단축키 의미를 바꾸지 않음).
    private func applyKeyEquivalent(_ item: NSMenuItem, _ key: String, _ mask: NSEvent.ModifierFlags) {
        item.keyEquivalent = key
        item.keyEquivalentModifierMask = mask
    }

    @objc private func translateSelectedMail() {
        AppModel.shared.translateSelectedMail()
    }

    @objc private func showMailWindow() {
        AppModel.shared.showMainWindow()
    }

    @objc private func openMailFile() {
        AppModel.shared.showMainWindow()
        AppModel.shared.showImporter = true
    }

    @objc private func clearMailDocument() {
        AppModel.shared.closeDocument()
    }

    @objc private func toggleMailToolbarButton() {
        if MailToolbarButton.shared.isEnabled {
            MailToolbarButton.shared.disable()
        } else {
            MailToolbarButton.shared.enable()
        }
    }

    // 아래 메뉴 동작은 모두 HTT 메인 창(하나뿐인 일반 창)의 해당 섹션을 연다. 별도 창을 만들지 않는다.

    private func isBackgroundOrLoginLaunch(notification: Notification) -> Bool {
        if isExplicitBackgroundLaunch() {
            return true
        }
        if let isDefault = (notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool) ??
                           ((notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? NSNumber)?.boolValue) {
            if !isDefault {
                return true
            }
        }
        return false
    }

    /// 브라우저 도우미·백그라운드 인자·로그인 항목처럼 근거가 분명한 자동 실행.
    private func isExplicitBackgroundLaunch() -> Bool {
        if BrowserIntegration.shared.launchedByBrowser {
            return true
        }
        let args = CommandLine.arguments
        if args.contains("-login") || args.contains("--login") ||
           args.contains("-background") || args.contains("--background") {
            return true
        }
        if let event = NSAppleEventManager.shared().currentAppleEvent {
            let lginKeyword = AEKeyword(0x6c67696e)
            if event.attributeDescriptor(forKeyword: lginKeyword) != nil ||
               event.paramDescriptor(forKeyword: lginKeyword) != nil {
                return true
            }
        }
        return false
    }

    /// 로그인 항목·서비스 항목 실행의 표준 표시(keyAEPropData). 권한 화면 복구에서 제외할 때만 쓴다.
    private func isLoginOrServiceItemLaunch() -> Bool {
        guard let reason = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue else { return false }
        return reason == OSType(keyAELaunchedAsLogInItem) || reason == OSType(keyAELaunchedAsServiceItem)
    }

    private func isURLOrDocumentLaunch() -> Bool {
        if launchedWithOpenURL {
            return true
        }
        if let event = NSAppleEventManager.shared().currentAppleEvent {
            if event.eventID == AEEventID(kAEGetURL) || event.eventID == AEEventID(kAEOpenDocuments) {
                return true
            }
        }
        for arg in CommandLine.arguments.dropFirst() {
            if arg.hasPrefix("-") { continue }
            if let url = URL(string: arg), let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" || scheme == "file" {
                return true
            }
            let path = NSString(string: arg).expandingTildeInPath
            if FileManager.default.fileExists(atPath: path) {
                return true
            }
        }
        return false
    }

    private func showDockIconForBrowser() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        applyBundleIcon()
    }

    @objc private func showHome() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
    }

    @objc private func showOverview() {
        MailWindowCoordinator.shared.showWorkbench(section: .home)
    }

    @objc private func showGuide() {
        MailWindowCoordinator.shared.showWorkbench(section: .help)
    }

    @objc private func showFirstRunSetup() {
        FirstRunSetupCoordinator.shared.presentFromSettings()
    }

    @objc private func showSettings() {
        MailWindowCoordinator.shared.presentWorkbenchPreservingSelection()
        let nav = UnifiedNavigationModel.shared
        nav.openCurrentContextSettings(
            appModel: HTDHostExport.shared.appModel,
            currentToolID: HTDHostExport.shared.hostedToolID,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func toggleDockIcon(_ sender: NSMenuItem? = nil) {
        DockVisibilityStore.shared.showDockIcon.toggle()
        sender?.state = DockVisibilityStore.shared.showDockIcon ? .on : .off
    }

    @objc private func selectIconStyle(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let style = HTTIconStyle(rawValue: rawValue) else { return }
        HTTAppearanceStore.shared.iconStyle = style
        if let parentMenu = sender.menu {
            for item in parentMenu.items {
                if let itemRaw = item.representedObject as? String {
                    item.state = (itemRaw == rawValue) ? .on : .off
                }
            }
        }
    }

    @objc private func openEmbeddedBrowser() {
        showDockIconForBrowser()
        EmbeddedBrowser.open()
    }

    /// 파일 › 새 브라우저 창(⌘N): 지금 앞의 창은 그대로 두고 독립된 브라우저 창을 하나 더 연다.
    @objc private func openNewBrowserWindow() {
        showDockIconForBrowser()
        EmbeddedBrowser.openNewWindow()
    }

    @objc private func showBrowserSetup() {
        MailWindowCoordinator.shared.presentWorkbenchPreservingSelection()
        UnifiedNavigationModel.shared.openFeatureSettings(
            for: .browser,
            appModel: HTDHostExport.shared.appModel,
            currentToolID: HTDHostExport.shared.hostedToolID,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showGestures() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.presentWorkbenchPreservingSelection()
        UnifiedNavigationModel.shared.openBrowserSettingsPane(
            .gestures,
            appModel: HTDHostExport.shared.appModel,
            currentToolID: HTDHostExport.shared.hostedToolID,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showInputSettings() {
        MailWindowCoordinator.shared.presentWorkbenchPreservingSelection()
        UnifiedNavigationModel.shared.openFeatureSettings(
            for: .inputHelper,
            appModel: HTDHostExport.shared.appModel,
            currentToolID: HTDHostExport.shared.hostedToolID,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showDownloads() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        UnifiedNavigationModel.shared.selectDestination(
            .downloads,
            appModel: HTDHostExport.shared.appModel,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showPlanner() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        UnifiedNavigationModel.shared.selectDestination(
            .planner,
            appModel: HTDHostExport.shared.appModel,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showTranslation() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        UnifiedNavigationModel.shared.selectDestination(
            .translation,
            appModel: HTDHostExport.shared.appModel,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showInputHelper() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        UnifiedNavigationModel.shared.selectDestination(
            .inputHelper,
            appModel: HTDHostExport.shared.appModel,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showServerStatus() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        UnifiedNavigationModel.shared.selectDestination(
            .server,
            appModel: HTDHostExport.shared.appModel,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showMacManagement() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        UnifiedNavigationModel.shared.selectDestination(
            .macManagement,
            appModel: HTDHostExport.shared.appModel,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showMacManagementSettings() {
        MailWindowCoordinator.shared.presentWorkbenchPreservingSelection()
        UnifiedNavigationModel.shared.openFeatureSettings(
            for: .macManagement,
            appModel: HTDHostExport.shared.appModel,
            currentToolID: HTDHostExport.shared.hostedToolID,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func showCleanUSB() {
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        UnifiedNavigationModel.shared.selectDestination(
            .usbDrives,
            appModel: HTDHostExport.shared.appModel,
            selectTool: HTDHostExport.shared.selectToolFromSidebar,
            clearTool: HTDHostExport.shared.clearHostedTool
        )
    }

    @objc private func toggleHandyDictation() {
        HandyDictationController.shared.toggleEnabled()
    }

    @objc private func copyHandyDictation() {
        HandyDictationController.shared.copyLastTranscript()
    }

    @objc func showClipboardHistory() {
        // 상태 메뉴 클릭은 앱을 활성화하지 않으므로 패널 활성화 전에 원래 앱·창·입력위치를 캡처 (메뉴 열림 시점에는 AX 질의 없음)
        ClipboardPasteCoordinator.shared.captureOriginTarget()
        ClipboardHistoryPanelController.shared.toggle()
    }

    @objc private func openCaptureStudio() {
        HanCaptureStudio.shared.showOrRecapture()
    }

    @objc private func captureWholeScreenFromMenu() {
        HanCaptureStudio.shared.captureFromMenu(mode: .screen)
    }

    @objc private func captureRegionOrWindowFromMenu() {
        HanCaptureStudio.shared.captureFromMenu(mode: .region)
    }

    @objc private func startRecordingPickerFromMenu() {
        HanCaptureStudio.shared.startRecordingPicker(fromHotkey: false)
    }

    @objc private func stopRecordingFromMenu() {
        HanCaptureStudio.shared.stopRecordingFromMenu()
    }

    @objc private func openCaptureAccessibilitySettings() {
        HanCaptureShortcuts.shared.openAccessibilitySettings()
    }

    private func buildQuickCaptureCommandItems() -> [HTDHostCommandItem] {
        var items: [HTDHostCommandItem] = [
            HTDHostCommandItem(
                id: "tools.quickCapture.screen",
                title: "전체 화면",
                systemImage: "macwindow.on.rectangle",
                shortcutHint: "⇧⌘3",
                keyEquivalent: "3",
                keyEquivalentModifierMask: [.command, .shift],
                perform: { [weak self] in self?.captureWholeScreenFromMenu() }
            ),
            HTDHostCommandItem(
                id: "tools.quickCapture.region",
                title: "영역·창",
                systemImage: "crop",
                toolTip: "영역 선택 중 Space로 창 선택과 전환",
                shortcutHint: "⇧⌘4",
                keyEquivalent: "4",
                keyEquivalentModifierMask: [.command, .shift],
                perform: { [weak self] in self?.captureRegionOrWindowFromMenu() }
            ),
            HTDHostCommandItem(
                id: "tools.quickCapture.record",
                title: "녹화 선택",
                systemImage: "record.circle",
                shortcutHint: "⇧⌘5",
                keyEquivalent: "5",
                keyEquivalentModifierMask: [.command, .shift],
                perform: { [weak self] in self?.startRecordingPickerFromMenu() }
            )
        ]

        if HanCaptureStudio.shared.isRecordingActive {
            items.append(HTDHostCommandItem(id: "tools.quickCapture.recordingSep", title: "", isEnabled: false, kind: .separator))
            items.append(HTDHostCommandItem(
                id: "tools.quickCapture.stopRecording",
                title: "녹화 완료",
                systemImage: "stop.circle.fill",
                perform: { [weak self] in self?.stopRecordingFromMenu() }
            ))
        }

        items.append(HTDHostCommandItem(id: "tools.quickCapture.statusSep", title: "", isEnabled: false, kind: .separator))
        for (index, status) in HanCaptureShortcuts.shared.statuses.enumerated() {
            items.append(HTDHostCommandItem(
                id: "tools.quickCapture.status.\(index)",
                title: "\(status.action.keyDisplay): \(status.shortBadge)",
                isEnabled: false,
                kind: .info
            ))
        }
        if HanCaptureShortcuts.shared.needsPermissionForFallback {
            items.append(HTDHostCommandItem(
                id: "tools.quickCapture.accessibilitySettings",
                title: "손쉬운 사용 권한 열기…",
                systemImage: "lock.shield",
                perform: { [weak self] in self?.openCaptureAccessibilitySettings() }
            ))
        }
        return items
    }

    @objc private func toggleInputMateEnabled() {
        InputMateCoordinator.shared.toggleEnabled()
    }

    @objc private func openAccessibilitySettings() {
        InputMateCoordinator.shared.appState.requestAccessibilityAndRetry()
    }

    @objc private func cancelExternalTranslation() {
        viewModel.cancelExternalTranslation()
    }

    /// ⌘W: HTT 메인 창(하나뿐인 일반 창)이 앞에 있으면 그 창을 닫고(메인 창을 닫으면 메일 내용도 지운다), 아니면 화면 번역 캡처를 끝낸다.
    @objc private func closeFrontWindow() {
        closeKeyWindowLikeShortcut()
    }

    /// 네 손가락 닫기 등 내부 호출용: ⌘W와 동일한 정상 닫기 경로(메인 스레드 AppKit만 사용).
    func closeKeyWindowLikeShortcut() {
        if let key = NSApp.keyWindow {
            // ⌘N·탭 분리로 만든 추가 브라우저 창이 앞이면 그 창의 탭 닫기 규칙을 따른다(창마다 따로).
            if UnifiedBrowserManager.shared.handleCloseShortcutInAdditionalWindow(key) {
                return
            }
            if key !== overlay.panel, MailWindowCoordinator.shared.isWorkbenchWindow(key) {
                if UnifiedBrowserManager.shared.closeLoungeIfShown(in: key) {
                    return
                }
                if HTDHostExport.shared.hostedToolID != nil {
                    HTDHostExport.shared.showBrowser()
                    return
                }
                HTDHostExport.shared.handleCloseBrowserShortcut()
                return
            }
            if key !== overlay.panel, key.styleMask.contains(.closable) {
                key.performClose(nil)
                return
            }
        }
        overlay.hide()
    }

    @objc private func handleAppQuit(_ sender: Any?) {
        closeBrowserWindows()
    }

    private func closeBrowserWindows() {
        for window in NSApp.windows where MailWindowCoordinator.shared.isWorkbenchWindow(window) {
            if window.isVisible {
                window.performClose(nil)
            }
        }
        // ⌘N·탭 분리로 연 추가 브라우저 창도 '브라우저 창 닫기'에 함께 닫는다.
        for window in NSApp.windows where UnifiedBrowserManager.shared.isAdditionalBrowserWindow(window) {
            window.performClose(nil)
        }
        UnifiedBrowserManager.shared.terminateBrowserExecution()
    }

    @objc private func terminateHanTool(_ sender: Any?) {
        relaunchAfterQuitRequested = false
        NSApp.terminate(sender)
    }

    /// Normal approved quit followed by launching the current installed bundle once.
    @objc private func restartHanTool(_ sender: Any?) {
        relaunchAfterQuitRequested = true
        NSApp.terminate(sender)
    }

    private func launchCurrentBundleAfterExit() {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: bundleURL.path) else { return }
        let pid = ProcessInfo.processInfo.processIdentifier
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "pid=\"$1\"; app=\"$2\"; i=0; while kill -0 \"$pid\" 2>/dev/null && [ \"$i\" -lt 200 ]; do /bin/sleep 0.05; i=$((i + 1)); done; if ! kill -0 \"$pid\" 2>/dev/null; then exec /usr/bin/open \"$app\"; fi",
            "hantool-relaunch",
            String(pid),
            bundleURL.path
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    private func isSystemTerminationRequest() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == AEEventID(kAEQuitApplication),
              let reason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue else {
            return false
        }
        return [OSType(kAEQuitAll), OSType(kAELogOut), OSType(kAEReallyLogOut),
                OSType(kAEShutDown), OSType(kAERestart)].contains(reason)
    }

    @objc private func setAsDefaultBrowser() {
        requestDefaultBrowser(schemes: ["https", "http"])
    }

    private func requestDefaultBrowser(schemes: [String]) {
        guard let scheme = schemes.first else { return }
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL,
                                                 toOpenURLsWithScheme: scheme) { [weak self] error in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let error {
                    if (error as NSError).code == NSUserCancelledError { return }
                    let alert = NSAlert()
                    alert.messageText = "기본 브라우저 설정을 완료하지 못했습니다"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                    return
                }
                self.requestDefaultBrowser(schemes: Array(schemes.dropFirst()))
            }
        }
    }

    private func toggleLoginItemByUserClick() {
        loginItem.reloadStatusNow()
        if loginItem.menuStatus == .enabled {
            loginItem.disableByUserClick()
        } else {
            loginItem.enableByUserClick()
        }
        refreshHostCommandsIfNeeded()
    }

    @objc private func openLoginItemsSettings() {
        loginItem.openSystemSettings()
    }

    @objc func checkForUpdates() {
        updater.checkForUpdates()
    }

    @objc private func toggleAutomaticUpdates() {
        updater.setAutomaticallyUpdates(!updater.automaticallyUpdates)
    }

    /// HTT 정보: 표준 정보 패널로 version 기능을 표시한다.
    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    // MARK: - 앱 메뉴

    private func buildMainMenu() {
        let mainMenu = NSMenu()

        // 1. 앱 이름 메뉴 (한툴): 앱 관련 명령(정보, 업데이트, 설정, Dock/아이콘 스타일, 종료)
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(item("한툴 정보", #selector(showAbout)))
        appMenu.addItem(item("업데이트 확인…", #selector(checkForUpdates)))
        appMenu.addItem(.separator())
        let settings = NSMenuItem(title: "설정…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(item("초기 설정…", #selector(showFirstRunSetup)))
        let dockItem = NSMenuItem(title: "Dock 아이콘 표시", action: #selector(toggleDockIcon(_:)), keyEquivalent: "")
        dockItem.target = self
        dockItem.state = DockVisibilityStore.shared.showDockIcon ? .on : .off
        appMenu.addItem(dockItem)

        let iconStyleMenu = NSMenu()
        let currentIconStyle = HTTAppearanceStore.shared.iconStyle
        for style in HTTIconStyle.allCases {
            let styleItem = NSMenuItem(title: style.displayName, action: #selector(selectIconStyle(_:)), keyEquivalent: "")
            styleItem.target = self
            styleItem.representedObject = style.rawValue
            styleItem.state = (style == currentIconStyle) ? .on : .off
            iconStyleMenu.addItem(styleItem)
        }
        let iconStyleItem = NSMenuItem(title: "아이콘 스타일", action: nil, keyEquivalent: "")
        iconStyleItem.submenu = iconStyleMenu
        appMenu.addItem(iconStyleItem)
        appMenu.addItem(.separator())

        // 서비스 메뉴
        let servicesItem = NSMenuItem(title: "서비스", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "서비스")
        servicesItem.submenu = servicesMenu
        appMenu.addItem(servicesItem)
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())

        let hideAppItem = NSMenuItem(title: "한툴 가리기", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(hideAppItem)
        let hideOthersItem = NSMenuItem(title: "기타 가리기", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        let unhideAllItem = NSMenuItem(title: "모두 보기", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(unhideAllItem)
        appMenu.addItem(.separator())

        // 창닫기와 앱 종료 구분: Cmd+Q는 한툴 종료, 브라우저 창 닫기는 단축키 없이 메뉴로 제공
        let closeBrowser = NSMenuItem(title: "브라우저 창 닫기", action: #selector(handleAppQuit(_:)), keyEquivalent: "")
        closeBrowser.target = self
        appMenu.addItem(closeBrowser)
        let terminateItem = NSMenuItem(title: "한툴 종료", action: #selector(terminateHanTool(_:)), keyEquivalent: "q")
        terminateItem.target = self
        appMenu.addItem(terminateItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 2. 이동 메뉴: 한브라 사이드바 순서(브라우저, 다운로드, 플래너, 번역, 입력 도우미, Mac 관리, USB 드라이브, 서버 현황, 클립보드)와 일치
        let navMenuItem = NSMenuItem()
        let navMenu = NSMenu(title: "이동")
        let navBrowser = NSMenuItem(title: "브라우저", action: #selector(showHome), keyEquivalent: "b")
        navBrowser.keyEquivalentModifierMask = [.command, .shift]
        navBrowser.target = self
        navMenu.addItem(navBrowser)

        let navDownloads = NSMenuItem(title: "다운로드", action: #selector(showDownloads), keyEquivalent: "j")
        navDownloads.keyEquivalentModifierMask = [.command, .shift]
        navDownloads.target = self
        navMenu.addItem(navDownloads)

        let navPlanner = NSMenuItem(title: "플래너", action: #selector(showPlanner), keyEquivalent: "p")
        navPlanner.keyEquivalentModifierMask = [.command, .shift]
        navPlanner.target = self
        navMenu.addItem(navPlanner)

        let navTranslation = NSMenuItem(title: "번역", action: #selector(showTranslation), keyEquivalent: "")
        navTranslation.target = self
        navMenu.addItem(navTranslation)

        let navInput = NSMenuItem(title: "입력 도우미", action: #selector(showInputHelper), keyEquivalent: "")
        navInput.target = self
        navMenu.addItem(navInput)

        let navMac = NSMenuItem(title: "Mac 관리", action: #selector(showMacManagement), keyEquivalent: "")
        navMac.target = self
        navMenu.addItem(navMac)

        let navUSB = NSMenuItem(title: "USB 드라이브", action: #selector(showCleanUSB), keyEquivalent: "")
        navUSB.target = self
        navMenu.addItem(navUSB)

        let navServer = NSMenuItem(title: "서버 현황", action: #selector(showServerStatus), keyEquivalent: "")
        navServer.target = self
        navMenu.addItem(navServer)

        let navClipboard = NSMenuItem(title: "클립보드", action: #selector(showClipboardHistory), keyEquivalent: "")
        navClipboard.target = self
        navMenu.addItem(navClipboard)

        let navGestures = NSMenuItem(title: "제스쳐", action: #selector(showGestures), keyEquivalent: "")
        navGestures.target = self
        navMenu.addItem(navGestures)

        navMenu.addItem(.separator())
        navMenu.addItem(item("앱 상태 개요", #selector(showOverview), symbol: "house"))
        navMenuItem.submenu = navMenu
        mainMenu.addItem(navMenuItem)

        // 3. 파일 / 메일 번역: 파일 열기, 메일 번역 등 기존 파일 관련 기능 유지
        let mailMenuItem = NSMenuItem()
        let mailMenu = NSMenu(title: "파일")
        let newBrowserWindow = NSMenuItem(title: "새 브라우저 창", action: #selector(openNewBrowserWindow), keyEquivalent: "n")
        newBrowserWindow.target = self
        mailMenu.addItem(newBrowserWindow)
        mailMenu.addItem(.separator())
        let openFile = NSMenuItem(title: "파일 열기…", action: #selector(openMailFile), keyEquivalent: "o")
        openFile.target = self
        mailMenu.addItem(openFile)
        let translateMail = NSMenuItem(title: "메일 번역", action: #selector(translateSelectedMail), keyEquivalent: "t")
        translateMail.keyEquivalentModifierMask = [.command, .shift]
        translateMail.target = self
        mailMenu.addItem(translateMail)
        mailMenu.addItem(item("메일·이미지 번역 열기", #selector(showMailWindow)))
        mailMenu.addItem(.separator())
        mailMenu.addItem(item("Mail 위 번역 버튼 켜기/끄기", #selector(toggleMailToolbarButton)))
        mailMenu.addItem(.separator())
        let clear = NSMenuItem(title: "현재 내용 지우기", action: #selector(clearMailDocument), keyEquivalent: String(UnicodeScalar(NSBackspaceCharacter)!))
        clear.keyEquivalentModifierMask = [.command]
        clear.target = self
        mailMenu.addItem(clear)
        mailMenuItem.submenu = mailMenu
        mainMenu.addItem(mailMenuItem)

        // 4. 편집: 텍스트 선택/복사/붙여넣기/실행취소
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "편집")
        editMenu.addItem(NSMenuItem(title: "실행 취소", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "다시 실행", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "오려두기", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "복사하기", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "붙여넣기", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "전체 선택", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 5. 윈도우: 캡처 제어, 창 닫기
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "윈도우")
        let show = NSMenuItem(title: "화면 번역", action: #selector(showOverlay), keyEquivalent: "0")
        show.target = self
        windowMenu.addItem(show)
        let hide = NSMenuItem(title: "번역 종료", action: #selector(hideOverlay), keyEquivalent: "")
        hide.target = self
        windowMenu.addItem(hide)
        let close = NSMenuItem(title: "창 닫기", action: #selector(closeFrontWindow), keyEquivalent: "w")
        close.target = self
        windowMenu.addItem(close)
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        // 6. 도움말
        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: "도움말")
        helpMenu.addItem(item("사용 방법…", #selector(showGuide)))
        helpMenu.addItem(item("한툴 정보", #selector(showAbout)))
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = helpMenu
    }

    private func appearanceModifiers(includeShift: Bool) -> UInt32 {
        includeShift
            ? UInt32(cmdKey | controlKey | optionKey | shiftKey)
            : UInt32(cmdKey | controlKey | optionKey)
    }

    func setAppearanceIncludeShift(_ includeShift: Bool) {
        guard includeShift != appearanceIncludeShift else {
            appearanceShortcutError = nil
            return
        }

        let previousHotKey = appearanceHotKey
        let previousIncludeShift = appearanceIncludeShift
        previousHotKey?.unregister()

        let newDisplay = includeShift ? "⇧⌃⌥⌘D" : "⌃⌥⌘D"
        let newHotKey = GlobalHotKey(keyCode: UInt32(kVK_ANSI_D),
                                     id: GlobalHotKey.appearanceHotKeyID,
                                     modifiers: appearanceModifiers(includeShift: includeShift),
                                     display: newDisplay) { [weak self] in
            self?.toggleSystemAppearance()
        }
        newHotKey.register()

        if newHotKey.isRegistered {
            appearanceHotKey = newHotKey
            appearanceIncludeShift = includeShift
            UserDefaults.standard.set(includeShift, forKey: Self.appearanceIncludeShiftDefaultsKey)
            appearanceShortcutError = nil
            writeDiagnostics()
        } else {
            let failureMessage = newHotKey.statusDescription
            previousHotKey?.register()
            appearanceHotKey = previousHotKey
            appearanceIncludeShift = previousIncludeShift
            appearanceShortcutError = failureMessage
            writeDiagnostics()
        }
    }

    /// macOS 전체 라이트↔다크 모드를 시스템 현재 상태 기준으로 전환한다.
    /// System Events AppleScript는 메인 스레드를 막지 않도록 백그라운드에서 실행하며, 실패 시 오류를 숨기지 않고 보고한다.
    private func toggleSystemAppearance() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let source = #"tell application "System Events" to tell appearance preferences to set dark mode to not dark mode"#
            var errorInfo: NSDictionary?
            let script = NSAppleScript(source: source)
            let result = script?.executeAndReturnError(&errorInfo)
            if result == nil || errorInfo != nil {
                let message = (errorInfo?[NSAppleScript.errorMessage] as? String)
                    ?? (errorInfo?[NSAppleScript.errorBriefMessage] as? String)
                    ?? "macOS 라이트/다크 모드 전환에 실패했습니다."
                NSLog("HanTool appearance toggle failed: %@", message)
                DispatchQueue.main.async {
                    self?.viewModel.status = .error("화면 모드 전환 실패: \(message)")
                }
            }
        }
    }

    // MARK: - 진단 로그 (비밀 정보 없음)

    /// 설치 경로, 버전, 로그인 항목/단축키/업데이터/번역 방식 이름만 기록한다. 화면·메일 내용과 텍스트는 기록하지 않는다.
    private func writeDiagnostics() {
        let info = Bundle.main.infoDictionary ?? [:]
        let lines = [
            "time=\(ISO8601DateFormatter().string(from: Date()))",
            "version=\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))",
            "bundleIdentifier=\(Bundle.main.bundleIdentifier ?? "?")",
            "bundlePath=\(Bundle.main.bundlePath)",
            "executable=\(Bundle.main.executablePath ?? "?")",
            "loginItemStatus=\(loginItem.status.rawValue) \(loginItem.statusDescription)",
            "loginItemPreference=\(loginItem.preference.map { String($0) } ?? "unset")",
            "loginItemError=\(loginItem.lastError ?? "none")",
            "hotKey=\(hotKey?.statusDescription ?? "none")",
            "appearanceHotKey=\(appearanceHotKey?.statusDescription ?? "none")",
            "captureShortcuts=\(HanCaptureShortcuts.shared.statuses.map { $0.statusDescription }.joined(separator: "; "))",
            "mailToolbarButton=\(MailToolbarButton.shared.isEnabled)",
            "translationBackend=\(TranslationBackendStore.shared.backend.rawValue)",
            "browserBridgeEnabled=\(BrowserIntegration.shared.isEnabled) launchedByBrowser=\(BrowserIntegration.shared.launchedByBrowser)",
            "updater=\(updater.statusDescription)",
            "feedURL=\(info["SUFeedURL"] as? String ?? "none")",
            "publicKeyPresent=\(!((info["SUPublicEDKey"] as? String) ?? "").isEmpty)"
        ]
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/ScreenTranslator", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? (lines.joined(separator: "\n") + "\n").write(to: dir.appendingPathComponent("diagnostics.log"), atomically: true, encoding: .utf8)
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// '현재 내용 지우기'(⌘⌫)는 메인 창의 메일·이미지 번역 섹션이 앞에 있을 때만 동작한다(다른 섹션의 입력 중 실수로 지우지 않게).
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(clearMailDocument) {
            return NSApp.keyWindow.map { MailWindowCoordinator.shared.isMailWindow($0) } ?? false
        }
        return true
    }
}
