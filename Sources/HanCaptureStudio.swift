import AppKit
import CoreGraphics
import SwiftUI

// MARK: - Studio Mode & Display Helpers

enum HanCaptureStudioTab: String, CaseIterable, Identifiable {
    case screenshot
    case recording

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenshot: return "스크린샷"
        case .recording: return "화면 녹화"
        }
    }

    var systemImage: String {
        switch self {
        case .screenshot: return "camera.viewfinder"
        case .recording: return "record.circle"
        }
    }
}

enum ScreenshotCaptureMode: String {
    case screen
    case window
    case region
}

// MARK: - Interactive Region Selection Overlay (Multi-Display Aware)

@MainActor
private final class HanRegionSelectionController {
    private var windows: [NSWindow] = []
    private var completion: ((CGRect?) -> Void)?

    func selectRegion(completion: @escaping (CGRect?) -> Void) {
        self.completion = completion
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            completion(nil)
            return
        }

        for screen in screens {
            let overlay = HanRegionOverlayWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            overlay.level = .screenSaver
            overlay.isOpaque = false
            overlay.backgroundColor = NSColor.black.withAlphaComponent(0.22)
            overlay.hasShadow = false
            overlay.ignoresMouseEvents = false
            overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

            let selectionView = HanRegionOverlayView(frame: NSRect(origin: .zero, size: screen.frame.size))
            selectionView.onComplete = { [weak self] appKitGlobalRect in
                self?.finish(with: appKitGlobalRect)
            }
            overlay.contentView = selectionView
            overlay.makeKeyAndOrderFront(nil)
            windows.append(overlay)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func cancel() {
        finish(with: nil)
    }

    private func finish(with appKitGlobalRect: CGRect?) {
        let cb = completion
        completion = nil
        for w in windows {
            w.orderOut(nil)
        }
        windows.removeAll()

        guard let appKitRect = appKitGlobalRect, appKitRect.width >= 16, appKitRect.height >= 16 else {
            cb?(nil)
            return
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
        let quartzRect = CGRect(
            x: appKitRect.origin.x,
            y: primaryHeight - (appKitRect.origin.y + appKitRect.height),
            width: appKitRect.width,
            height: appKitRect.height
        )
        cb?(quartzRect)
    }
}

private final class HanRegionOverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class HanRegionOverlayView: NSView {
    var onComplete: ((CGRect?) -> Void)?
    private var startLocalPoint: CGPoint?
    private var currentLocalPoint: CGPoint?

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onComplete?(nil)
            return
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        startLocalPoint = pt
        currentLocalPoint = pt
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        currentLocalPoint = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = startLocalPoint, let end = currentLocalPoint, let window else {
            onComplete?(nil)
            return
        }
        let localRect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        let globalRect = window.convertToScreen(localRect)
        onComplete?(globalRect)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.black.withAlphaComponent(0.24).setFill()
        bounds.fill()

        let promptText = "녹화할 영역을 드래그하세요 (ESC: 취소)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let textSize = promptText.size(withAttributes: attrs)
        let bannerRect = CGRect(
            x: bounds.midX - (textSize.width + 24) * 0.5,
            y: bounds.maxY - 68,
            width: textSize.width + 24,
            height: textSize.height + 14
        )
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: bannerRect, xRadius: 8, yRadius: 8).fill()
        promptText.draw(at: CGPoint(x: bannerRect.minX + 12, y: bannerRect.minY + 7), withAttributes: attrs)

        guard let start = startLocalPoint, let end = currentLocalPoint else { return }
        let selectionRect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        NSColor.clear.setFill()
        selectionRect.fill(using: .copy)
        NSColor.white.setStroke()
        let border = NSBezierPath(rect: selectionRect)
        border.lineWidth = 2
        border.stroke()
    }
}

// MARK: - Studio Coordinator & Public Entry Points

final class HanCaptureStudio: NSObject, NSWindowDelegate {
    static let shared = HanCaptureStudio()

    private var windowController: NSWindowController?
    private var studioViewModel: HanCaptureStudioViewModel?

    private override init() {
        super.init()
    }

    func show() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.presentStudioWindowOnMain()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.presentStudioWindowOnMain()
                }
            }
        }
    }

    @MainActor
    private func presentStudioWindowOnMain() {
        if let window = windowController?.window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let vm = HanCaptureStudioViewModel()
        vm.onHideWindowForCapture = { [weak self] in
            self?.windowController?.window?.orderOut(nil)
        }
        vm.onRestoreWindowAfterCapture = { [weak self] in
            guard let window = self?.windowController?.window else { return }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        self.studioViewModel = vm

        let rootView = HanCaptureStudioView(viewModel: vm)
        let hostingController = NSHostingController(rootView: rootView)

        let window = NSWindow(contentViewController: hostingController)
        window.title = "HanTool 화면 캡처·녹화"
        window.setContentSize(NSSize(width: 980, height: 680))
        window.minSize = NSSize(width: 820, height: 560)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        let controller = NSWindowController(window: window)
        self.windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated {
            guard let viewModel = studioViewModel else {
                return true
            }
            return viewModel.handleWindowCloseRequest(window: sender)
        }
    }

    func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            studioViewModel?.cleanupOnClose()
            studioViewModel = nil
            windowController = nil
        }
    }

    func applicationShouldTerminate() -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let viewModel = studioViewModel else {
                return .terminateNow
            }
            return viewModel.handleApplicationTerminateRequest()
        }
    }

    func applicationWillTerminate() {
        MainActor.assumeIsolated {
            studioViewModel?.cleanupOnClose()
            studioViewModel = nil
            windowController = nil
        }
    }

    // MARK: - Explicit Direct CLI (`HanTool capture ...`)

    static func runCLI(_ args: [String]) -> Int32 {
        // Expected args: [executablePath, "capture", ...]
        let subArgs = Array(args.dropFirst(2))
        if subArgs.isEmpty || subArgs.contains("--help") || subArgs.contains("-h") {
            printCLIHelp()
            return 0
        }

        enum CLIMode {
            case screen(displayIndex: Int)
            case window(windowID: UInt32?)
            case region(rect: CGRect?)
        }

        var selectedMode: CLIMode?
        var modeCount = 0
        var outputPath: String?

        var idx = 0
        while idx < subArgs.count {
            let arg = subArgs[idx]
            switch arg {
            case "--screen":
                modeCount += 1
                var displayIndex = 1
                if idx + 1 < subArgs.count, !looksLikeCLIFlag(subArgs[idx + 1]) {
                    guard let parsed = Int(subArgs[idx + 1]), parsed >= 1 else {
                        writeStdErr("오류: --screen 디스플레이 번호는 1 이상의 정수여야 합니다: \(subArgs[idx + 1])\n")
                        return 2
                    }
                    displayIndex = parsed
                    idx += 1
                }
                selectedMode = .screen(displayIndex: displayIndex)

            case "--window":
                modeCount += 1
                var windowID: UInt32?
                if idx + 1 < subArgs.count, !looksLikeCLIFlag(subArgs[idx + 1]) {
                    guard let parsed = UInt32(subArgs[idx + 1]), parsed > 0 else {
                        writeStdErr("오류: --window 창 ID는 양의 정수여야 합니다: \(subArgs[idx + 1])\n")
                        return 2
                    }
                    windowID = parsed
                    idx += 1
                }
                selectedMode = .window(windowID: windowID)

            case "--region":
                modeCount += 1
                var rect: CGRect?
                if idx + 1 < subArgs.count, !looksLikeCLIFlag(subArgs[idx + 1]) {
                    guard let parsedRect = parseRegionRect(subArgs[idx + 1]) else {
                        writeStdErr("오류: --region 형식은 x,y,w,h (예: 100,100,800,600) 여야 합니다: \(subArgs[idx + 1])\n")
                        return 2
                    }
                    rect = parsedRect
                    idx += 1
                }
                selectedMode = .region(rect: rect)

            case "--output", "-o":
                guard idx + 1 < subArgs.count else {
                    writeStdErr("오류: \(arg) 뒤에 출력 PNG 파일 경로가 필요합니다.\n")
                    return 2
                }
                outputPath = subArgs[idx + 1]
                idx += 1

            default:
                writeStdErr("오류: 알 수 없는 옵션입니다: \(arg)\n")
                printCLIHelp()
                return 2
            }
            idx += 1
        }

        if modeCount == 0 {
            writeStdErr("오류: --screen, --window, --region 중 하나를 지정해야 합니다.\n")
            printCLIHelp()
            return 2
        }
        if modeCount > 1 {
            writeStdErr("오류: --screen, --window, --region은 한 번에 하나만 지정할 수 있습니다.\n")
            return 2
        }
        guard let rawOutputPath = outputPath, !rawOutputPath.isEmpty else {
            writeStdErr("오류: --output <경로>가 필요합니다.\n")
            return 2
        }

        let resolvedURL = resolveCLIPath(rawOutputPath)
        let fm = FileManager.default

        // No clobber before capture
        if fm.fileExists(atPath: resolvedURL.path) {
            writeStdErr("오류: 대상 파일이 이미 존재하여 덮어쓰지 않고 중단했습니다: \(resolvedURL.path)\n")
            return 4
        }

        let parentDir = resolvedURL.deletingLastPathComponent()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: parentDir.path, isDirectory: &isDir), isDir.boolValue else {
            writeStdErr("오류: 출력 폴더가 존재하지 않습니다: \(parentDir.path)\n")
            return 1
        }

        guard CGPreflightScreenCaptureAccess() else {
            writeStdErr("오류: 화면 녹화 권한이 없습니다. 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 실행 터미널 또는 HanTool을 허용한 뒤 다시 시도해 주세요.\n")
            return 5
        }

        let tempURL = fm.temporaryDirectory.appendingPathComponent("hantool-cli-\(UUID().uuidString).png")
        defer {
            try? fm.removeItem(at: tempURL)
        }

        var scArgs = ["-x", "-t", "png"]
        var isInteractive = false

        switch selectedMode! {
        case .screen(let displayIndex):
            var count: UInt32 = 0
            CGGetActiveDisplayList(0, nil, &count)
            var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
            CGGetActiveDisplayList(count, &displays, &count)
            guard displayIndex >= 1, displayIndex <= Int(count) else {
                writeStdErr("오류: 디스플레이 번호 \(displayIndex)을 찾을 수 없습니다 (현재 연결 수: \(count)).\n")
                return 1
            }
            let bounds = CGDisplayBounds(displays[displayIndex - 1])
            scArgs += ["-R", "\(Int(bounds.origin.x.rounded())),\(Int(bounds.origin.y.rounded())),\(Int(bounds.width.rounded())),\(Int(bounds.height.rounded()))"]

        case .window(let windowID):
            if let windowID {
                scArgs += ["-l", "\(windowID)"]
            } else {
                isInteractive = true
                scArgs += ["-w"]
            }

        case .region(let rect):
            if let rect {
                scArgs += ["-R", "\(Int(rect.origin.x.rounded())),\(Int(rect.origin.y.rounded())),\(Int(rect.width.rounded())),\(Int(rect.height.rounded()))"]
            } else {
                isInteractive = true
                scArgs += ["-i"]
            }
        }
        scArgs.append(tempURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = scArgs
        let errPipe = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            writeStdErr("오류: screencapture 실행 실패: \(error.localizedDescription)\n")
            return 1
        }

        let exists = fm.fileExists(atPath: tempURL.path)
        let size = (try? fm.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber)?.int64Value ?? 0

        if !exists || size == 0 {
            if isInteractive && proc.terminationStatus != 0 {
                writeStdErr("캡처가 사용자에 의해 취소되었습니다.\n")
                return 3
            }
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            writeStdErr(errText.isEmpty ? "오류: 캡처 파일을 생성하지 못했습니다.\n" : "오류: \(errText)\n")
            return 1
        }

        // Final no-clobber check right before moving to target
        if fm.fileExists(atPath: resolvedURL.path) {
            writeStdErr("오류: 저장 직전에 대상 파일이 이미 존재함이 확인되어 중단했습니다: \(resolvedURL.path)\n")
            return 4
        }

        do {
            try fm.moveItem(at: tempURL, to: resolvedURL)
            print(resolvedURL.path)
            return 0
        } catch {
            writeStdErr("오류: 파일 저장 실패: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func looksLikeCLIFlag(_ token: String) -> Bool {
        if token == "-h" || token == "-o" || token.hasPrefix("--") {
            return true
        }
        return false
    }

    private static func parseRegionRect(_ raw: String) -> CGRect? {
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 4,
              let x = Double(parts[0]),
              let y = Double(parts[1]),
              let w = Double(parts[2]),
              let h = Double(parts[3]),
              w > 0,
              h > 0 else {
            return nil
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func resolveCLIPath(_ raw: String) -> URL {
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return cwd.appendingPathComponent(expanded).standardizedFileURL
    }

    private static func writeStdErr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    private static func printCLIHelp() {
        let help = """
        HanTool capture — macOS 화면 캡처 CLI

        사용법:
          HanTool capture --screen [디스플레이번호] --output <경로.png>
          HanTool capture --window [창ID] --output <경로.png>
          HanTool capture --region [x,y,w,h] --output <경로.png>

        옵션:
          --screen [N]       전체 화면 캡처 (N 생략 시 1번 주 디스플레이)
          --window [ID]      창 캡처 (ID 생략 시 클릭으로 창 선택)
          --region [x,y,w,h] 영역 캡처 (좌표 생략 시 드래그로 영역 선택)
          --output, -o <경로> 저장할 PNG 경로 (기존 파일 덮어쓰기 금지)
          --help, -h         도움말 출력

        종료 코드:
          0  성공 (저장된 경로를 stdout에 출력)
          1  일반 캡처 또는 파일 입출력 오류
          2  잘못된 인자 또는 사용법 오류
          3  사용자가 대화형 캡처를 취소함
          4  출력 파일이 이미 존재함 (덮어쓰기 차단)
          5  화면 녹화 권한이 거부됨
        """
        print(help)
    }
}

// MARK: - Studio View Model

@MainActor
final class HanCaptureStudioViewModel: ObservableObject {
    @Published var selectedTab: HanCaptureStudioTab = .screenshot
    @Published var selectedDisplayIndex: Int = 0
    @Published var displays: [RecordingSourceDescriptor] = []

    @Published var screenshotPermissionMissing: Bool = false
    @Published var isCapturingScreenshot: Bool = false
    @Published var screenshotBannerMessage: String?

    let editorState = CaptureEditorState()
    let recorder = HanScreenRecorder()

    var onHideWindowForCapture: (() -> Void)?
    var onRestoreWindowAfterCapture: (() -> Void)?

    private var tempScreenshotURLs: [URL] = []
    private var regionSelector: HanRegionSelectionController?
    private var activeScreenshotProcess: Process?

    init() {
        refreshDisplays()
    }

    func refreshDisplays() {
        displays = recorder.availableDisplays()
        if selectedDisplayIndex >= displays.count {
            selectedDisplayIndex = 0
        }
    }

    var currentSelectedDisplay: RecordingSourceDescriptor {
        if displays.indices.contains(selectedDisplayIndex) {
            return displays[selectedDisplayIndex]
        }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return RecordingSourceDescriptor(
            label: "기본 디스플레이 (\(Int(bounds.width))×\(Int(bounds.height)))",
            quartzBounds: bounds,
            backingScale: NSScreen.main?.backingScaleFactor ?? 2.0
        )
    }

    func captureScreenshot(mode: ScreenshotCaptureMode) {
        guard !isCapturingScreenshot else { return }

        if editorState.hasUnsavedWork || !tempScreenshotURLs.isEmpty {
            let title = editorState.hasUnsavedWork
                ? "저장하지 않은 캡처 또는 주석이 있습니다."
                : "현재 열려 있는 캡처 이미지가 있습니다."
            let confirmed = confirmDiscardIfNeeded(
                title: title,
                message: "새 스크린샷을 캡처하면 현재 이미지와 주석이 새 캡처로 대체됩니다.",
                confirmTitle: "버리고 새로 캡처"
            )
            guard confirmed else { return }
        }

        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            screenshotPermissionMissing = true
            screenshotBannerMessage = "화면 녹화 권한이 필요합니다. 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 HanTool을 허용한 뒤 다시 시도해 주세요."
            return
        }

        screenshotPermissionMissing = false
        screenshotBannerMessage = nil
        isCapturingScreenshot = true
        refreshDisplays()

        let displayTarget = currentSelectedDisplay
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hantool-shot-\(UUID().uuidString).png")

        onHideWindowForCapture?()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self else { return }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")

            var args = ["-x", "-t", "png"]
            let sourceLabel: String
            let isInteractive: Bool

            switch mode {
            case .screen:
                isInteractive = false
                let b = displayTarget.quartzBounds
                args += ["-R", "\(Int(b.origin.x.rounded())),\(Int(b.origin.y.rounded())),\(Int(b.width.rounded())),\(Int(b.height.rounded()))"]
                sourceLabel = displayTarget.label
            case .window:
                isInteractive = true
                args += ["-w"]
                sourceLabel = "선택한 창"
            case .region:
                isInteractive = true
                args += ["-i"]
                sourceLabel = "선택한 영역"
            }
            args.append(tempURL.path)
            proc.arguments = args

            let errPipe = Pipe()
            proc.standardError = errPipe
            self.activeScreenshotProcess = proc

            let procBox = StudioUncheckedSendableBox(proc)
            let pipeBox = StudioUncheckedSendableBox(errPipe)

            DispatchQueue.global(qos: .userInitiated).async {
                let proc = procBox.value
                let errPipe = pipeBox.value
                var runError: Error?
                do {
                    try proc.run()
                    proc.waitUntilExit()
                } catch {
                    runError = error
                }

                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                DispatchQueue.main.async { [weak self] in
                    guard let self else {
                        try? FileManager.default.removeItem(at: tempURL)
                        return
                    }
                    if self.activeScreenshotProcess === proc {
                        self.activeScreenshotProcess = nil
                    }
                    self.isCapturingScreenshot = false
                    self.onRestoreWindowAfterCapture?()

                    if let runError {
                        try? FileManager.default.removeItem(at: tempURL)
                        self.screenshotBannerMessage = "캡처 실행 오류(\(runError.localizedDescription)). 기존 편집 내용은 유지됩니다."
                        return
                    }

                    let fm = FileManager.default
                    let size = (try? fm.attributesOfItem(atPath: tempURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                    guard fm.fileExists(atPath: tempURL.path), size > 0, let image = NSImage(contentsOf: tempURL) else {
                        try? fm.removeItem(at: tempURL)
                        if isInteractive && proc.terminationStatus != 0 {
                            self.screenshotBannerMessage = "캡처를 취소했습니다. 기존 편집 내용은 그대로 유지됩니다."
                        } else {
                            self.screenshotBannerMessage = errText.isEmpty
                                ? "캡처 이미지를 가져오지 못했습니다. 화면 녹화 권한을 확인해 주세요."
                                : "캡처 오류: \(errText)"
                        }
                        return
                    }

                    for oldURL in self.tempScreenshotURLs where oldURL != tempURL {
                        try? fm.removeItem(at: oldURL)
                    }
                    self.tempScreenshotURLs = [tempURL]
                    self.editorState.loadCapture(
                        url: tempURL,
                        image: image,
                        sourceLabel: sourceLabel,
                        backingScale: displayTarget.backingScale
                    )
                }
            }
        }
    }

    func startDisplayRecording() {
        guard !recorder.isSessionActive, recorder.activeDraft?.isExporting != true else { return }
        guard confirmDiscardExistingRecordingDraftIfNeeded(confirmTitle: "버리고 새 녹화") else { return }
        refreshDisplays()
        recorder.startRecording(descriptor: currentSelectedDisplay, requireClickTracking: true)
    }

    func startRegionRecording() {
        guard !recorder.isSessionActive, recorder.activeDraft?.isExporting != true, regionSelector == nil else { return }
        guard confirmDiscardExistingRecordingDraftIfNeeded(confirmTitle: "버리고 새 녹화") else { return }
        refreshDisplays()
        onHideWindowForCapture?()
        let selector = HanRegionSelectionController()
        regionSelector = selector
        selector.selectRegion { [weak self] quartzRect in
            guard let self else { return }
            self.regionSelector = nil
            self.onRestoreWindowAfterCapture?()
            guard let quartzRect else { return }
            let descriptor = RecordingSourceDescriptor(
                label: "지정 영역 (\(Int(quartzRect.width))×\(Int(quartzRect.height)))",
                quartzBounds: quartzRect,
                backingScale: NSScreen.main?.backingScaleFactor ?? 2.0
            )
            self.recorder.startRecording(descriptor: descriptor, requireClickTracking: true)
        }
    }

    var hasUnsavedOrActiveWork: Bool {
        isCapturingScreenshot ||
        regionSelector != nil ||
        recorder.isSessionActive ||
        (recorder.activeDraft?.isExporting == true) ||
        recorder.activeDraft != nil ||
        editorState.hasUnsavedWork ||
        !tempScreenshotURLs.isEmpty
    }

    func handleWindowCloseRequest(window: NSWindow) -> Bool {
        guard hasUnsavedOrActiveWork else {
            return true
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        if recorder.isSessionActive {
            alert.messageText = "화면 녹화가 진행 중이거나 일시 중지 상태입니다."
            alert.informativeText = "창을 숨기면 현재 녹화 상태와 임시 파일이 유지되며, 스튜디오를 다시 열어 이어갈 수 있습니다."
        } else if recorder.activeDraft?.isExporting == true {
            alert.messageText = "영상 내보내기가 진행 중입니다."
            alert.informativeText = "창을 숨기면 내보내기가 계속 진행되며, 스튜디오를 다시 열어 확인할 수 있습니다."
        } else {
            alert.messageText = "저장하지 않은 작업 내용 또는 열린 초안이 있습니다."
            alert.informativeText = "창을 숨기면 캡처 이미지·녹화 초안·주석이 유지되며, 다시 열 때 이어서 작업할 수 있습니다."
        }

        alert.addButton(withTitle: "유지하고 창 숨기기")
        let cancelBtn = alert.addButton(withTitle: "취소")
        cancelBtn.keyEquivalent = "\u{1b}"
        let discardBtn = alert.addButton(withTitle: "버리고 닫기")
        discardBtn.hasDestructiveAction = true

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            window.orderOut(nil)
            return false
        case .alertThirdButtonReturn:
            cleanupOnClose()
            return true
        default:
            return false
        }
    }

    func handleApplicationTerminateRequest() -> NSApplication.TerminateReply {
        guard hasUnsavedOrActiveWork else {
            return .terminateNow
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        if recorder.isSessionActive {
            alert.messageText = "화면 녹화가 진행 중이거나 일시 중지 상태입니다."
            alert.informativeText = "지금 종료하면 진행 중인 녹화와 임시 파일이 삭제됩니다."
        } else if recorder.activeDraft?.isExporting == true {
            alert.messageText = "영상 내보내기가 진행 중입니다."
            alert.informativeText = "지금 종료하면 내보내기가 중단되고 임시 녹화 초안이 삭제됩니다."
        } else {
            alert.messageText = "저장하지 않은 캡처 또는 녹화 초안이 있습니다."
            alert.informativeText = "지금 종료하면 현재 캡처 이미지·녹화 초안·편집 내용이 삭제됩니다."
        }

        let keepBtn = alert.addButton(withTitle: "유지하고 계속 작업")
        keepBtn.keyEquivalent = "\u{1b}"
        let discardBtn = alert.addButton(withTitle: "버리고 종료")
        discardBtn.hasDestructiveAction = true

        switch alert.runModal() {
        case .alertSecondButtonReturn:
            cleanupOnClose()
            return .terminateNow
        default:
            onRestoreWindowAfterCapture?()
            return .terminateCancel
        }
    }

    func requestNewRecordingFromDraft() {
        guard recorder.activeDraft?.isExporting != true else { return }
        guard confirmDiscardExistingRecordingDraftIfNeeded(confirmTitle: "버리고 새 녹화") else { return }
        recorder.discardDraftAndCleanup()
    }

    private func confirmDiscardExistingRecordingDraftIfNeeded(confirmTitle: String) -> Bool {
        guard let draft = recorder.activeDraft else { return true }
        let title = draft.hasUnsavedWork
            ? "저장하지 않은 녹화 영상 또는 편집 내용이 있습니다."
            : "현재 열려 있는 녹화 초안이 있습니다."
        return confirmDiscardIfNeeded(
            title: title,
            message: "새 녹화를 시작하면 현재 녹화 원본과 확대·배경·주석 편집 내용이 삭제됩니다.",
            confirmTitle: confirmTitle
        )
    }

    func requestCancelActiveRecording() {
        if recorder.isSessionActive {
            let confirmed = confirmDiscardIfNeeded(
                title: "진행 중인 녹화를 취소할까요?",
                message: "지금까지 녹화된 영상과 클릭 기록이 모두 삭제됩니다.",
                confirmTitle: "녹화 버리기"
            )
            guard confirmed else { return }
        }
        recorder.cancelRecordingAndDiscard()
    }

    private func confirmDiscardIfNeeded(title: String, message: String, confirmTitle: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        let cancelBtn = alert.addButton(withTitle: "취소")
        cancelBtn.keyEquivalent = "\u{1b}"
        let discardBtn = alert.addButton(withTitle: confirmTitle)
        discardBtn.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func cleanupOnClose() {
        regionSelector?.cancel()
        regionSelector = nil
        if let shotProc = activeScreenshotProcess {
            if shotProc.isRunning {
                shotProc.terminate()
            }
            activeScreenshotProcess = nil
        }
        isCapturingScreenshot = false
        recorder.cancelRecordingAndDiscard()
        editorState.clearCapture()
        for url in tempScreenshotURLs {
            try? FileManager.default.removeItem(at: url)
        }
        tempScreenshotURLs.removeAll()
    }
}

private final class StudioUncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Studio Main SwiftUI View

struct HanCaptureStudioView: View {
    @ObservedObject var viewModel: HanCaptureStudioViewModel
    @ObservedObject private var recorder: HanScreenRecorder

    init(viewModel: HanCaptureStudioViewModel) {
        self.viewModel = viewModel
        self._recorder = ObservedObject(wrappedValue: viewModel.recorder)
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeader
            Divider()

            switch viewModel.selectedTab {
            case .screenshot:
                screenshotTabContent
            case .recording:
                recordingTabContent
            }
        }
    }

    private var topHeader: some View {
        HStack(spacing: 14) {
            Picker("작업 모드", selection: $viewModel.selectedTab) {
                ForEach(HanCaptureStudioTab.allCases) { tab in
                    Label(tab.title, systemImage: tab.systemImage).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 240)
            .disabled(recorder.phase == .recording || recorder.phase == .pausing || recorder.phase == .finalizing)

            if viewModel.displays.count > 1 {
                Picker("대상 화면", selection: $viewModel.selectedDisplayIndex) {
                    ForEach(Array(viewModel.displays.enumerated()), id: \.offset) { idx, item in
                        Text(item.label).tag(idx)
                    }
                }
                .frame(maxWidth: 260)
                .disabled(recorder.phase == .recording || recorder.phase == .pausing || recorder.phase == .finalizing)
            }

            Spacer()

            if viewModel.selectedTab == .screenshot {
                HStack(spacing: 8) {
                    Button {
                        viewModel.captureScreenshot(mode: .screen)
                    } label: {
                        Label("전체 화면", systemImage: "macwindow.on.rectangle")
                    }
                    .disabled(viewModel.isCapturingScreenshot)

                    Button {
                        viewModel.captureScreenshot(mode: .window)
                    } label: {
                        Label("창 선택", systemImage: "macwindow")
                    }
                    .disabled(viewModel.isCapturingScreenshot)

                    Button {
                        viewModel.captureScreenshot(mode: .region)
                    } label: {
                        Label("영역 선택", systemImage: "crop")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isCapturingScreenshot)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var screenshotTabContent: some View {
        VStack(spacing: 0) {
            if let banner = viewModel.screenshotBannerMessage {
                HStack(spacing: 10) {
                    Image(systemName: viewModel.screenshotPermissionMissing ? "lock.shield" : "info.circle")
                        .foregroundStyle(viewModel.screenshotPermissionMissing ? .orange : .secondary)
                    Text(banner)
                        .font(.callout)
                    Spacer()
                    if viewModel.screenshotPermissionMissing {
                        Button("시스템 설정 열기") {
                            viewModel.openScreenRecordingSettings()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color.orange.opacity(0.10))
                Divider()
            }

            HanCaptureEditorView(state: viewModel.editorState) {
                viewModel.captureScreenshot(mode: .region)
            }
        }
    }

    @ViewBuilder
    private var recordingTabContent: some View {
        switch recorder.phase {
        case .ready:
            if let draft = recorder.activeDraft {
                HanCaptureRecordingEditorView(draft: draft) {
                    viewModel.requestNewRecordingFromDraft()
                }
            } else {
                recordingLauncherView
            }

        case .recording, .pausing, .pausedByUser, .pausedClickUnavailable, .finalizing:
            recordingSessionActiveView

        case .permissionDenied(let msg):
            permissionDeniedView(message: msg)

        case .failed(let msg):
            recordingFailedView(message: msg)

        case .idle:
            recordingLauncherView
        }
    }

    private var recordingLauncherView: some View {
        VStack(spacing: 18) {
            Image(systemName: "record.circle")
                .font(.system(size: 44))
                .foregroundStyle(.red)

            Text("화면 녹화 스튜디오")
                .font(.title2.weight(.semibold))

            Text("녹화를 시작하면 원본 영상은 별도로 보존되며, 녹화 중에만 마우스 클릭 위치·시간을 수집해 자동 확대 초안을 만듭니다.\n키보드 입력이나 녹화 외 시간의 활동은 수집하지 않으며 외부로 전송되지 않습니다.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)

            HStack(spacing: 12) {
                Button {
                    viewModel.startDisplayRecording()
                } label: {
                    Label("선택한 화면 녹화 시작", systemImage: "record.circle.fill")
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)

                Button {
                    viewModel.startRegionRecording()
                } label: {
                    Label("영역 지정 녹화 시작", systemImage: "rectangle.dashed")
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
            }

            Text("대상: \(viewModel.currentSelectedDisplay.label) · 배율 \(String(format: "%.0fx", viewModel.currentSelectedDisplay.backingScale))")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var recordingSessionActiveView: some View {
        VStack(spacing: 18) {
            if case .pausedClickUnavailable(let reason) = recorder.phase {
                VStack(spacing: 12) {
                    Image(systemName: "hand.raised.circle.fill")
                        .font(.system(size: 38))
                        .foregroundStyle(.orange)
                    Text("클릭 위치 수집 불가로 일시 중지됨")
                        .font(.headline)
                    Text(reason)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520)

                    HStack(spacing: 10) {
                        Button("개인정보 설정 열기") {
                            viewModel.openAccessibilitySettings()
                        }
                        Button("권한 확인 후 재개") {
                            recorder.retryClickTrackingAndResume()
                        }
                        .buttonStyle(.borderedProminent)
                        Button("클릭 추적 없이 계속") {
                            recorder.continueWithoutClickTracking()
                        }
                        Button("취소") {
                            viewModel.requestCancelActiveRecording()
                        }
                    }
                }
                .padding(20)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.orange.opacity(0.10)))
            } else if recorder.phase == .finalizing {
                ProgressView("원본 녹화 파일을 정리하는 중입니다...")
                    .controlSize(.large)
            } else {
                HStack(spacing: 10) {
                    Circle()
                        .fill(recorder.phase == .recording ? Color.red : Color.orange)
                        .frame(width: 12, height: 12)
                    Text(recorder.phase == .recording ? "녹화 진행 중" : (recorder.phase == .pausing ? "일시 중지 중..." : "일시 중지됨"))
                        .font(.title3.weight(.semibold))
                }

                Text(RecordingDraftProject.formatTime(recorder.elapsedSeconds))
                    .font(.system(size: 42, weight: .medium, design: .monospaced))

                HStack(spacing: 14) {
                    Label("수집된 클릭: \(recorder.recordedClicks.count)회", systemImage: "cursorarrow.click")
                    Text("·")
                    Text(recorder.clickTrackingActive ? "클릭 위치·시간만 기록 중 (키 입력 미수집)" : "클릭 추적 비활성 모드")
                        .foregroundStyle(.secondary)
                }
                .font(.callout)

                HStack(spacing: 12) {
                    if recorder.phase == .recording || recorder.phase == .pausing {
                        Button {
                            recorder.pauseRecordingByUser()
                        } label: {
                            Label(recorder.phase == .pausing ? "일시 중지 중..." : "일시 중지", systemImage: "pause.fill")
                        }
                        .disabled(recorder.phase == .pausing)
                    } else {
                        Button {
                            recorder.resumeRecordingByUser()
                        } label: {
                            Label("재개", systemImage: "play.fill")
                        }
                    }

                    Button {
                        recorder.stopRecording()
                    } label: {
                        Label("녹화 완료 및 편집", systemImage: "stop.circle.fill")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(recorder.phase == .pausing)

                    Button("취소") {
                        viewModel.requestCancelActiveRecording()
                    }
                    .disabled(recorder.phase == .pausing)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func permissionDeniedView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text("화면 녹화 권한이 필요합니다")
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 500)

            HStack(spacing: 10) {
                Button("시스템 설정 열기") {
                    viewModel.openScreenRecordingSettings()
                }
                .buttonStyle(.borderedProminent)

                Button("다시 시도") {
                    viewModel.startDisplayRecording()
                }

                Button("돌아가기") {
                    recorder.cancelRecordingAndDiscard()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func recordingFailedView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 38))
                .foregroundStyle(.red)
            Text("녹화를 완료하지 못했습니다")
                .font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 500)

            Button("처음으로 돌아가기") {
                recorder.cancelRecordingAndDiscard()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}
