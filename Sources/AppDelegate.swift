import AppKit
import HTTThemeCore
import Carbon.HIToolbox
import Combine
import HTTHTDCore
import ServiceManagement
import SwiftUI

private final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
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

            iconImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            iconImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconImageView.widthAnchor.constraint(equalToConstant: hasImage ? 16 : 0),
            iconImageView.heightAnchor.constraint(equalToConstant: hasImage ? 16 : 0),

            titleLabel.leadingAnchor.constraint(equalTo: iconImageView.trailingAnchor, constant: hasImage ? 8 : 0),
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
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 20, alignment: .leading)
        }
        .accessibilityLabel("\(label): \(rate.value) \(rate.unit)")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var overlay: OverlayPanelController!
    private let viewModel = AppViewModel()
    private let loginItem = LoginItemManager()
    private let updater = UpdaterManager()
    private var hotKey: GlobalHotKey?
    private var mailHotKey: GlobalHotKey?
    private var browserHotKey: GlobalHotKey?

    /// '제스쳐 › 단축키'에 보여 주는 전역 단축키의 지금 등록 상태.
    var globalShortcuts: [(keys: String, title: String, status: String)] {
        [(GlobalHotKey.displayString, "투명 캡처 영역 번역", hotKey?.statusDescription ?? "등록 전"),
         (GlobalHotKey.mailDisplayString, "Mail에서 선택한 메일 번역", mailHotKey?.statusDescription ?? "등록 전"),
         (GlobalHotKey.browserDisplayString, "한툴 브라우저 열기", browserHotKey?.statusDescription ?? "등록 전")]
    }
    private var statusItem: NSStatusItem?
    private var networkRateStatusItem: NSStatusItem?
    private var cachedNormalMenuBarIcon: NSImage?
    private var cachedLockedMenuBarIcon: NSImage?
    private var mainStatusMenu: NSMenu?
    private var networkRateMenu: NSMenu?
    private var networkRateCancellables = Set<AnyCancellable>()
    private var trackpadLockCancellable: AnyCancellable?
    private var isStatusMenuOpen = false
    private var explicitAppTerminationRequested = false

    private var duplicateLaunchTarget: NSRunningApplication?
    private var duplicateLaunchExit: DispatchWorkItem?
    private var launchFinished = false
    private var duplicateURLForwarded = false
    private var duplicateForwardedURLs: Set<String> = []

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
        explicitAppTerminationRequested = true
        NSApp.terminate(nil)
    }

    private func forwardDuplicateURLs(_ urls: [URL]) {
        guard let target = duplicateLaunchTarget, !target.isTerminated else { return }
        let valid = EmbeddedBrowser.forwardableWebURLs(urls).filter {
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

        // 선택한 메일 번역 전역 단축키(⌃⌥⇧⌘M). 화면 번역 단축키와 독립적으로 등록·실패 처리한다.
        // 이 앱을 앞으로 가져오기 전에 Mail의 선택 메시지를 먼저 읽는다(AppModel.translateSelectedMail).
        let mailHotKey = GlobalHotKey(keyCode: UInt32(kVK_ANSI_M), id: GlobalHotKey.mailHotKeyID,
                                      display: GlobalHotKey.mailDisplayString) {
            AppModel.shared.translateSelectedMail()
        }
        mailHotKey.register()
        self.mailHotKey = mailHotKey

        // 브라우저 열기 전역 단축키(⇧⌃⌥⌘B). 다른 앱에서도 HTT 브라우저를 열거나 이미 열려 있으면 앞으로 가져온다.
        // 다른 앱과 키가 겹치면 등록되지 않으며, 그 사실을 상태 메뉴와 경고에 표시한다(다른 앱 설정은 바꾸지 않는다).
        let browserHotKey = GlobalHotKey(keyCode: UInt32(kVK_ANSI_B), id: GlobalHotKey.browserHotKeyID,
                                         display: GlobalHotKey.browserDisplayString) { [weak self] in
            self?.showDockIconForBrowser()
            EmbeddedBrowser.open()
        }
        browserHotKey.register()
        self.browserHotKey = browserHotKey
        if !browserHotKey.isRegistered, case .idle = viewModel.status {
            viewModel.status = .error(browserHotKey.statusDescription)
        }

        // 보조키 더블탭 감시는 willFinishLaunching에서 정식 프로세스 판별 즉시 시작됨 (중복 등록 방지)
        // 클립보드 히스토리 및 단축키(Shift 유지 + Command 2회 탭) 감시 시작
        ClipboardHistoryStore.shared.start()
        ClipboardHistoryShortcut.shared.start()
        // 오프라인 받아쓰기(선택 기능, 기본 꺼짐): 켜져 있을 때만 🌐/Fn 두 번 탭 감시를 등록
        HandyDictationController.shared.start()

        // 메일 번역: Mail › 서비스 메뉴, Mail 위 번역 버튼(기본 켜짐)
        MailWindowCoordinator.shared.start()

        // InputMate 수명주기 시작 (이전은 Coordinator에서 관리)
        InputMateCoordinator.shared.start()
        // Mac 관리(BTN) 활성화 시 수명주기 시작
        BTNIntegration.shared.startIfEnabled()

        DockVisibilityStore.shared.applyInitial()
        loginItem.applyInitialDefaultIfNeeded()
        loginItem.refreshMenuStatus()
        WakeLaunchManager().applyInitialDefaultIfNeeded()
        updater.start()
        // 브라우저 번역 엔진 연결(허용했거나 브라우저 도우미가 실행한 경우에만 연다)
        BrowserIntegration.shared.applicationDidLaunch()
        UnifiedBrowserManager.shared.restoreTorrentWatchFolderIfEnabled()
        writeDiagnostics()

        // 콜드 유저 론칭(Dock/Finder/수동 실행): 브라우저 메인 창을 열고 Dock 아이콘을 표시한다.
        // 로그인 항목·잠자기 헬퍼·브라우저 도우미 백그라운드 시작 시에는 메뉴 막대 전용으로 유지한다.
        if !isBackgroundOrLoginLaunch(notification: notification) {
            showDockIconForBrowser()
            MailWindowCoordinator.shared.openBrowserMain()
        }
    }

    /// 업데이트 설치가 예약된 상태에서 HTT 안의 브라우저 다운로드나 작업이 진행 중이면 종료를 멈춘다.
    /// Sparkle은 앱이 종료되는 순간(applicationWillTerminate 이후) 설치를 시작하므로, 그 전인 이 단계에서만 막을 수 있다.
    /// 진행 중인 작업은 자동으로 종료하지 않으며, 작업이 끝나면 정상 종료·설치된다.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let explicit = explicitAppTerminationRequested
        explicitAppTerminationRequested = false
        if isSystemTerminationRequest() { return HanCaptureStudio.shared.applicationShouldTerminate() }
        guard explicit else {
            // 업데이트 '설치 후 재실행' 요청으로 닫히는 창은 사용자가 닫은 것이 아니므로 탭을 보관한다.
            if updater.consumeRelaunchRequest() { UnifiedBrowserManager.shared.holdBrowserSession() }
            closeBrowserWindows()
            return .terminateCancel
        }
        guard updater.hasPendingInstall, EmbeddedBrowser.isEmbeddedRunning() else {
            return HanCaptureStudio.shared.applicationShouldTerminate()
        }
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
        showDockIconForBrowser()
        MailWindowCoordinator.shared.openBrowserMain()
        return true
    }

    /// .eml·이미지·HTML·토렌트 파일 열기(Finder '다음으로 열기', Dock 아이콘으로 끌어놓기)
    func application(_ application: NSApplication, open urls: [URL]) {
        if duplicateLaunchTarget != nil {
            forwardDuplicateURLs(urls)
            return
        }
        // .torrent 파일 분기: 토렌트 다운로드 전용 페이지(다운로드 > 토렌트)로 연결하고 메일 번역으로 오인식되지 않게 차단
        let torrentURLs = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "torrent" }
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
        let nonTorrentURLs = urls.filter { !($0.isFileURL && $0.pathExtension.lowercased() == "torrent") }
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
        HanCaptureStudio.shared.applicationWillTerminate()
        if duplicateLaunchTarget != nil {
            duplicateLaunchExit?.cancel()
            return
        }
        // 어떤 탭·웹 보기도 해제하기 전에 저장한다(상태 메뉴 종료·로그아웃·재시동·업데이트 설치).
        UnifiedBrowserManager.shared.saveBrowserSession()
        BrowserDoubleTapShortcut.shared.stop()
        ClipboardHistoryShortcut.shared.stop()
        HandyDictationController.shared.stop()
        ClipboardHistoryStore.shared.stop()
        MailWindowCoordinator.shared.prepareForTermination()
        InputMateCoordinator.shared.stop()
        BTNIntegration.shared.stop()
        CCMBIntegration.shared.stop()
        BrowserIntegration.shared.applicationWillTerminate()
        UnifiedBrowserManager.shared.shutdown()
        viewModel.stop()
        AppModel.shared.closeDocument()
        hotKey?.unregister()
        mailHotKey?.unregister()
        browserHotKey?.unregister()
        overlay.stopMonitoring()
        overlay.hide()
    }

    // MARK: - 아이콘

    /// Info.plist의 CFBundleIconFile(AppIcon.icns)과 같은 리소스를 Dock 아이콘에도 명시적으로 적용한다.
    private func applyBundleIcon() {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = image
        }
    }

    /// 앱 아이콘 전체를 메뉴 막대 크기(18pt)로 축소한 이미지.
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
        let size = NSSize(width: 18, height: 18)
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
            button.toolTip = "한툴 (화면 \(GlobalHotKey.displayString) · 메일 \(GlobalHotKey.mailDisplayString) · 브라우저 \(GlobalHotKey.browserDisplayString))"
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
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

        // 2. 한브라 사이드바 9개 목적지를 1단계(최상위 행)에 순서대로 직접 나열 (이동 서브메뉴 없음)
        // 브라우저, 다운로드, 플래너, 번역, 입력 도우미, Mac 관리, USB 드라이브, 서버 현황, 클립보드
        let browserItem = item("브라우저", #selector(showHome), symbol: "globe")
        applyKeyEquivalent(browserItem, GlobalHotKey.browserKeyEquivalent, GlobalHotKey.browserModifierMask)
        menu.addItem(browserItem)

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

        // 3. 번역 및 도구 명령 (번역 명령/동적 상태/취소)
        let overlayVisible = overlay.isVisible
        let screenItem = item(overlayVisible ? "화면 번역 캡처 끝내기" : "화면 번역 캡처 시작", #selector(toggleOverlay),
                               symbol: "text.viewfinder")
        if !overlayVisible {
            applyKeyEquivalent(screenItem, GlobalHotKey.screenKeyEquivalent, GlobalHotKey.screenModifierMask)
        }
        menu.addItem(screenItem)

        let primary: NSMenuItem
        if viewModel.isExternalRunning {
            primary = item("외부 AI 번역 취소", #selector(cancelExternalTranslation), symbol: "xmark.circle")
            primary.isEnabled = true
        } else if viewModel.isProcessing {
            primary = item("선택 영역 번역 중…", nil, symbol: "camera.viewfinder")
            primary.isEnabled = false
        } else {
            let title = (viewModel.primaryAction == .showOriginal) ? "원문보기" : "선택 영역 번역"
            primary = item(title, #selector(performPrimaryAction), symbol: viewModel.primaryAction.systemImage)
            primary.isEnabled = true
        }
        menu.addItem(primary)

        if viewModel.status != .idle {
            menu.addItem(info(viewModel.status.koreanText))
        }

        let mailItem = item("Mail에서 선택한 메일 번역", #selector(translateSelectedMail), symbol: "envelope")
        applyKeyEquivalent(mailItem, GlobalHotKey.mailKeyEquivalent, GlobalHotKey.mailModifierMask)
        menu.addItem(mailItem)

        let captureStudioItem = item("화면 캡처·녹화", #selector(openCaptureStudio), symbol: "camera.viewfinder")
        captureStudioItem.toolTip = "화면 캡처 및 녹화 스튜디오 열기"
        menu.addItem(captureStudioItem)

        let dictation = HandyDictationController.shared
        let dictationItem = item(dictation.menuTitle, #selector(toggleHandyDictation), symbol: "mic")
        dictationItem.state = dictation.menuIsOn ? .on : .off
        menu.addItem(dictationItem)
        if dictation.lastTranscript != nil {
            menu.addItem(item("마지막 받아쓰기 복사", #selector(copyHandyDictation), symbol: "doc.on.doc"))
        }
        menu.addItem(.separator())

        // 4. 상태 / 설정 / 진단 / 경고 / 업데이트
        let settingsItem = item("현재 메뉴 설정…", #selector(showSettings), symbol: "gearshape")
        applyKeyEquivalent(settingsItem, ",", .command)
        menu.addItem(settingsItem)

        menu.addItem(item("기본 브라우저로 설정…", #selector(setAsDefaultBrowser), symbol: "globe"))

        let diagnostics = item("권한·연결 상태", nil, symbol: "info.circle")
        diagnostics.submenu = statusMenu()
        menu.addItem(diagnostics)

        if let warning = actionNeededWarningItem() {
            menu.addItem(warning)
        }
        menu.addItem(item("업데이트 확인…", #selector(checkForUpdates), symbol: "arrow.down.circle"))
        menu.addItem(.separator())

        // 5. 종료
        menu.addItem(item("한툴 종료", #selector(terminateHanTool(_:)), symbol: "power"))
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
    private func actionNeededWarningItem() -> NSMenuItem? {
        let hotKeyFailed = hotKey?.isRegistered == false || mailHotKey?.isRegistered == false || browserHotKey?.isRegistered == false
        let loginNeedsApproval = loginItem.menuStatus == .requiresApproval
        let inputNeedsAccessibility = InputMateCoordinator.shared.settings.preferences.isEnabled &&
            InputMateCoordinator.shared.appState.serviceStatus == .needsAccessibility
        guard hotKeyFailed || loginNeedsApproval || inputNeedsAccessibility else { return nil }

        if inputNeedsAccessibility {
            let warning = item("입력 도우미 손쉬운 사용 권한 필요", #selector(openAccessibilitySettings), symbol: "exclamationmark.triangle")
            warning.isEnabled = true
            return warning
        }

        let text = hotKeyFailed ? "단축키 등록 실패 — 앱 상태 확인" : "로그인 항목 승인 필요"
        let warning = item(text, hotKeyFailed ? nil : #selector(openLoginItemsSettings), symbol: "exclamationmark.triangle")
        warning.isEnabled = !hotKeyFailed
        return warning
    }

    /// 단축키 등록, 로그인 항목, 업데이트의 세부 진단 텍스트(평상시 숨겨둠)
    private func statusMenu() -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.addItem(info("화면 번역 단축키: \(hotKey?.statusDescription ?? "없음")"))
        submenu.addItem(info("메일 번역 단축키: \(mailHotKey?.statusDescription ?? "없음")"))
        submenu.addItem(info("브라우저 열기 단축키: \(browserHotKey?.statusDescription ?? "없음")"))
        submenu.addItem(.separator())
        submenu.addItem(info("로그인 항목: \(loginItem.lastError ?? loginItem.menuStatusDescription)"))
        if loginItem.menuStatus == .requiresApproval {
            submenu.addItem(item("로그인 항목 설정 열기…", #selector(openLoginItemsSettings), symbol: nil))
        }
        submenu.addItem(.separator())
        submenu.addItem(info("입력 도우미: \(InputMateCoordinator.shared.appState.statusText)"))
        if case .needsAccessibility = InputMateCoordinator.shared.appState.serviceStatus {
            submenu.addItem(item("손쉬운 사용 권한 설정 열기…", #selector(openAccessibilitySettings), symbol: nil))
        }
        submenu.addItem(.separator())
        submenu.addItem(info("Mac 관리: \(BTNIntegration.shared.statusSummary)"))
        submenu.addItem(.separator())
        submenu.addItem(info("업데이트: \(updater.lastCheckResult ?? updater.statusDescription)"))
        let auto = item("자동 업데이트", #selector(toggleAutomaticUpdates), symbol: nil)
        auto.isEnabled = updater.isAvailable
        auto.state = updater.automaticallyUpdates ? .on : .off
        submenu.addItem(auto)
        return submenu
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

    /// 전역 단축키(⌃⌥⇧⌘)와 같은 글자·보조키를 메뉴에도 그대로 보여준다(실제 단축키 의미를 바꾸지 않음).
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
        if BrowserIntegration.shared.launchedByBrowser {
            return true
        }
        let args = CommandLine.arguments
        if args.contains("-login") || args.contains("--login") ||
           args.contains("-background") || args.contains("--background") {
            return true
        }
        if let isDefault = (notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool) ??
                           ((notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? NSNumber)?.boolValue) {
            if !isDefault {
                return true
            }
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
        HanCaptureStudio.shared.show()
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
        if let key = NSApp.keyWindow {
            if key !== overlay.panel, MailWindowCoordinator.shared.isWorkbenchWindow(key) {
                if UnifiedBrowserManager.shared.closeLoungeIfShown(in: key) { return }
                HTDHostExport.shared.showBrowser()
                return
            }
            if key !== overlay.panel, key.styleMask.contains(.closable) {
                key.performClose(nil)
                return
            }
        }
        overlay.hide()
    }

    /// Cmd+Q is a browser-window command, even when no browser window is open.
    @objc private func handleAppQuit(_ sender: Any?) {
        closeBrowserWindows()
    }

    private func closeBrowserWindows() {
        for window in NSApp.windows where MailWindowCoordinator.shared.isWorkbenchWindow(window) {
            if window.isVisible {
                window.performClose(nil)
            }
        }
        UnifiedBrowserManager.shared.terminateBrowserExecution()
    }

    /// Only the explicit status-menu action requests a full application quit.
    @objc private func terminateHanTool(_ sender: Any?) {
        explicitAppTerminationRequested = true
        NSApp.terminate(sender)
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
        let settings = NSMenuItem(title: "환경설정…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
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

        // 종료와 창닫기 구분: Cmd+Q는 브라우저 창 닫기, 완전히 종료는 명시적으로 제공
        let closeBrowser = NSMenuItem(title: "브라우저 창 닫기", action: #selector(handleAppQuit(_:)), keyEquivalent: "q")
        closeBrowser.target = self
        appMenu.addItem(closeBrowser)
        let terminateItem = NSMenuItem(title: "한툴 종료", action: #selector(terminateHanTool(_:)), keyEquivalent: "")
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
        let openFile = NSMenuItem(title: "파일 열기…", action: #selector(openMailFile), keyEquivalent: "o")
        openFile.target = self
        mailMenu.addItem(openFile)
        let translateMail = NSMenuItem(title: "Mail에서 선택한 메일 번역", action: #selector(translateSelectedMail), keyEquivalent: "t")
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
        let redo = NSMenuItem(title: "실행 복귀", action: Selector(("redo:")), keyEquivalent: "z")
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
        let show = NSMenuItem(title: "화면 번역 캡처 시작", action: #selector(showOverlay), keyEquivalent: "0")
        show.target = self
        windowMenu.addItem(show)
        let hide = NSMenuItem(title: "화면 번역 캡처 끝내기", action: #selector(hideOverlay), keyEquivalent: "")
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
            "mailHotKey=\(mailHotKey?.statusDescription ?? "none")",
            "browserHotKey=\(browserHotKey?.statusDescription ?? "none")",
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
