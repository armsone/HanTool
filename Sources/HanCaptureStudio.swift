import AppKit
import CoreGraphics
import ImageIO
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

    /// backdrops: 먼저 고정해 둔 화면 이미지(키: CGDirectDisplayID). 있으면 오버레이가 그 이미지를 배경으로 그려
    /// 열려 있던 메뉴가 닫힌 뒤에도 같은 화면에서 영역을 고를 수 있다.
    func selectRegion(backdrops: [CGDirectDisplayID: NSImage] = [:], completion: @escaping (CGRect?) -> Void) {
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
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               let img = backdrops[CGDirectDisplayID(num.uint32Value)] {
                selectionView.backdrop = img
                overlay.isOpaque = true
            }
            selectionView.onComplete = { [weak self] appKitGlobalRect in
                self?.finish(with: appKitGlobalRect)
            }
            overlay.contentView = selectionView
            overlay.initialFirstResponder = selectionView
            overlay.makeKeyAndOrderFront(nil)
            overlay.makeFirstResponder(selectionView)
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
    var backdrop: NSImage?
    private var startLocalPoint: CGPoint?
    private var currentLocalPoint: CGPoint?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
        if let w = window, !w.isKeyWindow { w.makeKey() }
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
        backdrop?.draw(in: bounds)
        NSColor.black.withAlphaComponent(0.24).setFill()
        bounds.fill()

        let promptText = (backdrop != nil ? "캡처할 영역을 드래그하세요 (ESC: 취소)" : "녹화할 영역을 드래그하세요 (ESC: 취소)") as NSString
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
        if let backdrop {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: selectionRect).addClip()
            backdrop.draw(in: bounds)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            NSColor.clear.setFill()
            selectionRect.fill(using: .copy)
        }
        NSColor.white.setStroke()
        let border = NSBezierPath(rect: selectionRect)
        border.lineWidth = 2
        border.stroke()
    }
}

final class HanCaptureStudioWindow: NSWindow {
    var onEscapePressed: (() -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if attachedSheet == nil,
           (event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .leftMouseUp),
           let root = contentView,
           let canvas = visibleEditorCanvasView(in: root),
           canvas.handleWindowPanEvent(event) {
            return
        }
        super.sendEvent(event)
    }

    func visibleEditorCanvasView() -> HanCaptureCanvasNSView? {
        guard let root = contentView else { return nil }
        return visibleEditorCanvasView(in: root)
    }

    private func visibleEditorCanvasView(in view: NSView) -> HanCaptureCanvasNSView? {
        if let canvas = view as? HanCaptureCanvasNSView,
           !canvas.isHiddenOrHasHiddenAncestor,
           !canvas.visibleRect.isEmpty {
            return canvas
        }
        for subview in view.subviews {
            if let found = visibleEditorCanvasView(in: subview) {
                return found
            }
        }
        return nil
    }

    override func cancelOperation(_ sender: Any?) {
        if attachedSheet == nil, onEscapePressed?() == true {
            return
        }
        super.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty,
           attachedSheet == nil,
           onEscapePressed?() == true {
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - Recording Target Picker Panel (Shift+Cmd+5)

@MainActor
private final class HanRecordingModePickerController {
    private var panel: HanCaptureStudioWindow?

    var isVisible: Bool {
        panel?.isVisible == true
    }

    func show(
        displays: [RecordingSourceDescriptor],
        onChooseRegion: @escaping () -> Void,
        onChooseDisplay: @escaping (Int) -> Void,
        onOpenStudio: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        dismiss()

        let root = HanRecordingModePickerView(
            displays: displays,
            onChooseRegion: { [weak self] in
                self?.dismiss()
                onChooseRegion()
            },
            onChooseDisplay: { [weak self] idx in
                self?.dismiss()
                onChooseDisplay(idx)
            },
            onOpenStudio: { [weak self] in
                self?.dismiss()
                onOpenStudio()
            },
            onCancel: { [weak self] in
                self?.dismiss()
                onCancel()
            }
        )

        let hosting = NSHostingController(rootView: root)
        let width: CGFloat = 460
        let height: CGFloat = CGFloat(146 + max(1, displays.count) * 34)
        let win = HanCaptureStudioWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "화면 녹화 선택 (⇧⌘5)"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false
        win.contentViewController = hosting
        win.onEscapePressed = { [weak self] in
            self?.dismiss()
            onCancel()
            return true
        }

        let targetScreen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        if let screen = targetScreen {
            let vf = screen.visibleFrame
            let x = vf.midX - width * 0.5
            let y = vf.minY + max(48, vf.height * 0.14)
            win.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            win.center()
        }

        self.panel = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct HanRecordingModePickerView: View {
    let displays: [RecordingSourceDescriptor]
    let onChooseRegion: () -> Void
    let onChooseDisplay: (Int) -> Void
    let onOpenStudio: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("화면 녹화 선택", systemImage: "record.circle")
                    .font(.headline)
                Text("⇧⌘5")
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.secondary.opacity(0.18)))
                Spacer()
                Button("취소 (Esc)") {
                    onCancel()
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }

            Button {
                onChooseRegion()
            } label: {
                HStack {
                    Label("영역 드래그 후 녹화 시작", systemImage: "rectangle.dashed")
                    Spacer()
                    Text("클릭 후 영역 선택")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(displays.enumerated()), id: \.offset) { idx, display in
                    Button {
                        onChooseDisplay(idx)
                    } label: {
                        HStack {
                            Label("화면 녹화: \(display.label)", systemImage: "display")
                            Spacer()
                            Text("바로 녹화")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }

            HStack {
                Spacer()
                Button("스튜디오 열기") {
                    onOpenStudio()
                }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 460)
    }
}

// MARK: - Studio Coordinator & Public Entry Points

final class HanCaptureStudio: NSObject, NSWindowDelegate {
    static let shared = HanCaptureStudio()

    private var windowController: NSWindowController?
    private var studioViewModel: HanCaptureStudioViewModel?
    private var recordingPicker: HanRecordingModePickerController?
    private var presentationGeneration: Int = 0
    /// 스튜디오 창을 띄우거나 캡처 결과의 포커스를 되찾는 동안의 표시.
    /// 이 전환 중에 발생하는 앱 활성화는 사용자 Dock 클릭이 아니므로 본창을 다시 열지 않는다.
    private var isPresentingCaptureUI = false
    @MainActor var isSelectingScreenshot: Bool { studioViewModel?.isSelectingScreenshot ?? false }

    /// 캡처·녹화 UI가 전환 중이거나 캡처/영역 선택이 진행 중인지.
    /// 이 동안의 앱 활성화는 사용자 Dock 클릭으로 오인하지 않는다. 스튜디오 창이 단순히
    /// 열려 있는 상태는 포함하지 않아, 캡처가 끝난 뒤의 일반 Dock 동작은 그대로 둔다.
    @MainActor var isCaptureUIActive: Bool {
        if isPresentingCaptureUI { return true }
        if recordingPicker?.isVisible == true { return true }
        if studioViewModel?.isCapturePendingOrSelecting == true { return true }
        return false
    }

    private override init() {
        super.init()
    }

    var isRecordingActive: Bool {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { studioViewModel?.recorder.isSessionActive ?? false }
        }
        return false
    }

    /// 메뉴의 "캡처·녹화 스튜디오" 재실행 진입점.
    /// 메뉴·본문 "스튜디오 열기"가 함께 쓰는 진입점.
    /// 창이 없거나 숨겨져 있으면 창만 연다(캡처 시작 안 함). 창이 떠 있고 진행 중 작업이 없으면
    /// 탭과 관계없이 직전 방식(없으면 영역·창)으로 새로 캡처한다. 기존 녹화 초안은 그대로 보존된다.
    /// 캡처 지연·영역 선택 중에는 아무것도 하지 않고(숨겨진 창을 다시 올리지 않음),
    /// 녹화·내보내기 중에는 창만 앞에 둔다.
    func showOrRecapture() {
        let work = { [self] in
            MainActor.assumeIsolated {
                // 캡처 지연·영역 선택 중에는 창이 숨겨져 있어도 다시 올리지 않는다.
                if let vm = studioViewModel, vm.isCapturePendingOrSelecting { return }
                guard let vm = studioViewModel,
                      windowController?.window?.isVisible == true else {
                    presentStudioWindowOnMain()
                    return
                }
                if vm.isScreenshotBlockedByActiveWork {
                    presentStudioWindowOnMain()
                    return
                }
                vm.recaptureWithLastMode()
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async { work() } }
    }

    @MainActor
    func performShortcutAction(_ action: HanCaptureShortcutAction) {
        let vm = ensureViewModel()
        switch action {
        case .screenshotScreen:
            vm.captureScreenshot(mode: .screen, fromHotkey: true)
        case .screenshotRegion:
            vm.captureScreenshot(mode: .region, fromHotkey: true)
        case .screenRecording:
            startRecordingPicker(fromHotkey: true)
        }
    }

    @MainActor
    func captureFromMenu(mode: ScreenshotCaptureMode) {
        let vm = ensureViewModel()
        vm.captureScreenshot(mode: mode, fromHotkey: false)
    }

    @MainActor
    @discardableResult
    func openClipboardHistoryImage(_ item: ClipboardItem, from store: ClipboardHistoryStore? = nil) -> Bool {
        let vm = ensureViewModel()
        return vm.openClipboardHistoryImage(item, from: store ?? vm.clipboardStore)
    }

    @MainActor
    func startRecordingPicker(fromHotkey: Bool = false) {
        let vm = ensureViewModel()
        guard recordingPicker?.isVisible != true, !vm.isCapturePendingOrSelecting else { return }
        dismissRecordingPicker()
        if vm.recorder.isSessionActive || vm.recorder.activeDraft?.isExporting == true {
            vm.selectedTab = .recording
            presentStudioWindowOnMain()
            return
        }

        if vm.recorder.activeDraft != nil {
            vm.selectedTab = .recording
            presentStudioWindowOnMain()
            guard vm.confirmDiscardForExternalRecordingStart() else { return }
            vm.recorder.discardDraftAndCleanup()
        }

        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            vm.selectedTab = .recording
            vm.recorder.phase = .permissionDenied(
                "화면 녹화 권한이 필요합니다. 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 HanTool을 허용한 뒤 다시 시도해 주세요."
            )
            presentStudioWindowOnMain()
            return
        }

        vm.refreshDisplays()
        let wasVisible = (windowController?.window?.isVisible == true)
        if wasVisible {
            windowController?.window?.orderOut(nil)
        }

        let picker = HanRecordingModePickerController()
        self.recordingPicker = picker
        picker.show(
            displays: vm.displays,
            onChooseRegion: { [weak self] in
                guard let self else { return }
                self.recordingPicker = nil
                vm.selectedTab = .recording
                vm.startRegionRecording(restoreStudioOnlyIfWasVisible: wasVisible)
            },
            onChooseDisplay: { [weak self] index in
                guard let self else { return }
                self.recordingPicker = nil
                vm.selectedDisplayIndex = index
                vm.selectedTab = .recording
                vm.startDisplayRecording()
                self.presentStudioWindowOnMain()
            },
            onOpenStudio: { [weak self] in
                guard let self else { return }
                self.recordingPicker = nil
                vm.selectedTab = .recording
                self.presentStudioWindowOnMain()
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.recordingPicker = nil
                if wasVisible {
                    self.presentStudioWindowOnMain()
                }
            }
        )
    }

    @MainActor
    func stopRecordingFromMenu() {
        guard let vm = studioViewModel, vm.recorder.isSessionActive else { return }
        vm.selectedTab = .recording
        presentStudioWindowOnMain()
        vm.recorder.stopRecording()
    }

    @MainActor
    func dismissRecordingPicker() {
        recordingPicker?.dismiss()
        recordingPicker = nil
    }

    @MainActor
    func closeFromEditor() {
        windowController?.window?.performClose(nil)
    }

    func hideFromDragSave() {
        presentationGeneration &+= 1
        isPresentingCaptureUI = false
        windowController?.window?.orderOut(nil)
    }

    @MainActor
    private func ensureViewModel() -> HanCaptureStudioViewModel {
        if let vm = studioViewModel {
            return vm
        }
        let vm = HanCaptureStudioViewModel()
        vm.isStudioWindowVisible = { [weak self] in
            self?.windowController?.window?.isVisible == true
        }
        vm.onHideWindowForCapture = { [weak self] in
            self?.presentationGeneration &+= 1
            self?.isPresentingCaptureUI = false
            self?.windowController?.window?.orderOut(nil)
        }
        vm.onRestoreWindowAfterCapture = { [weak self] in
            self?.presentStudioWindowOnMain()
        }
        self.studioViewModel = vm
        return vm
    }

    @MainActor
    private func presentStudioWindowOnMain() {
        isPresentingCaptureUI = true
        presentationGeneration &+= 1
        let generation = presentationGeneration

        let window: NSWindow
        if let existing = windowController?.window {
            window = existing
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
        } else {
            let vm = ensureViewModel()
            let rootView = HanCaptureStudioView(viewModel: vm)
            let hostingController = NSHostingController(rootView: rootView)

            let newWindow = HanCaptureStudioWindow(contentViewController: hostingController)
            newWindow.title = "HanTool 화면 캡처·녹화"
            newWindow.setContentSize(NSSize(width: 980, height: 680))
            newWindow.minSize = NSSize(width: 820, height: 560)
            newWindow.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            newWindow.collectionBehavior.insert(.moveToActiveSpace)
            newWindow.center()
            newWindow.isReleasedWhenClosed = false
            newWindow.delegate = self
            newWindow.onEscapePressed = { [weak self, weak vm] in
                guard let self, let vm else { return false }
                return self.handleEscapeInStudio(viewModel: vm)
            }

            let controller = NSWindowController(window: newWindow)
            self.windowController = controller
            controller.showWindow(nil)
            newWindow.makeKeyAndOrderFront(nil)
            window = newWindow
        }

        requestAppFrontAndWindowFocus(window: window, generation: generation, attempt: 0)
    }

    @MainActor
    private func requestAppFrontAndWindowFocus(window: NSWindow, generation: Int, attempt: Int) {
        guard generation == presentationGeneration,
              windowController?.window === window,
              window.attachedSheet == nil else {
            // 새 표시 전환이 진행 중이면 그 전환의 표시를 유지한다.
            if generation == presentationGeneration {
                isPresentingCaptureUI = false
            }
            return
        }
        let vm = studioViewModel
        let needsCanvas = vm?.selectedTab == .screenshot && vm?.editorState.baseImage != nil
        let canvas = (window as? HanCaptureStudioWindow)?.visibleEditorCanvasView()
        let isEditingText = vm?.editorState.pendingTextNormalizedPoint != nil
        let canvasReady = !needsCanvas || isEditingText || (canvas != nil && window.firstResponder === canvas)
        let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let focused = isFrontmost && NSApp.isActive && window.isKeyWindow && canvasReady

        if attempt > 0 {
            guard window.isVisible, !window.isMiniaturized else {
                isPresentingCaptureUI = false
                return
            }
            if focused {
                isPresentingCaptureUI = false
                return
            }
        }
        if !focused {
            if !isFrontmost || !NSApp.isActive {
                NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
            }
            window.makeKeyAndOrderFront(nil)
            if needsCanvas, !isEditingText, let canvas, window.firstResponder !== canvas {
                window.makeFirstResponder(canvas)
            }
        }

        // The system region picker can restore the previous app after its process exits.
        // Recheck the first handoff even when it initially appears to have succeeded.
        let maxAttempts = 7
        guard attempt < maxAttempts else {
            isPresentingCaptureUI = false
            return
        }
        let delay: TimeInterval = attempt == 0 ? 0.18 : 0.08
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak window] in
            guard let self, let window else { return }
            self.requestAppFrontAndWindowFocus(window: window, generation: generation, attempt: attempt + 1)
        }
    }

    @MainActor
    private func handleEscapeInStudio(viewModel: HanCaptureStudioViewModel) -> Bool {
        guard viewModel.selectedTab == .screenshot else {
            return false
        }
        if viewModel.editorState.pendingCropRect != nil {
            viewModel.editorState.cancelPendingCrop()
            return true
        }
        if viewModel.editorState.pendingTextNormalizedPoint != nil {
            viewModel.editorState.cancelPendingText()
            return true
        }
        if viewModel.editorState.activeDraft != nil {
            viewModel.editorState.activeDraft = nil
            viewModel.editorState.liveMeasurementText = nil
            return true
        }
        if viewModel.editorState.baseImage != nil {
            guard viewModel.editorState.copyToClipboard() else {
                return true
            }
        }
        // Hide rather than closing/cleaning up so any unsaved recording draft or active video session is preserved.
        presentationGeneration &+= 1
        isPresentingCaptureUI = false
        windowController?.window?.orderOut(nil)
        return true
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
            presentationGeneration &+= 1
            isPresentingCaptureUI = false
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
    private var activeScreenshotMode: ScreenshotCaptureMode?
    var isSelectingScreenshot: Bool {
        isCapturingScreenshot && (activeScreenshotMode == .region || activeScreenshotMode == .window)
    }
    @Published var screenshotBannerMessage: String?
    /// 촬영 중 스튜디오 창을 임시로 숨길지 여부. 기본 꺼짐(보이던 창 그대로 유지).
    @Published var hideStudioDuringCapture: Bool = UserDefaults.standard.bool(forKey: "HanCaptureStudio.hideDuringCapture") {
        didSet { UserDefaults.standard.set(hideStudioDuringCapture, forKey: "HanCaptureStudio.hideDuringCapture") }
    }

    let clipboardStore: ClipboardHistoryStore
    let editorState: CaptureEditorState
    let recorder = HanScreenRecorder()

    var isStudioWindowVisible: (() -> Bool)?
    var onHideWindowForCapture: (() -> Void)?
    var onRestoreWindowAfterCapture: (() -> Void)?
    var confirmDiscardHandler: ((_ title: String, _ message: String, _ confirmTitle: String) -> Bool)?

    private var tempScreenshotURLs: [URL] = []
    private var regionSelector: HanRegionSelectionController?
    private var activeScreenshotProcess: Process?
    private var lastScreenshotMode: ScreenshotCaptureMode?
    /// 창 닫기/종료 정리 후 늦게 도착한 캡처 결과가 닫힌 스튜디오를 되살리지 않도록 하는 세대 번호.
    private var screenshotGeneration: Int = 0

    init(clipboardStore: ClipboardHistoryStore? = nil) {
        let resolvedStore = clipboardStore ?? .shared
        self.clipboardStore = resolvedStore
        self.editorState = CaptureEditorState(clipboardStore: resolvedStore)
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

    private func displayUnderCursorOrSelected() -> RecordingSourceDescriptor {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
            let bounds = CGDisplayBounds(displayID)
            let name = screen.localizedName.isEmpty ? "현재 디스플레이" : screen.localizedName
            return RecordingSourceDescriptor(
                label: "\(name) (\(Int(bounds.width))×\(Int(bounds.height)))",
                quartzBounds: bounds,
                backingScale: screen.backingScaleFactor
            )
        }
        return currentSelectedDisplay
    }

    /// 직전에 성공한 스크린샷 방식. 없으면 기본 방식(영역·창)을 쓴다.
    var screenshotModeForRecapture: ScreenshotCaptureMode { lastScreenshotMode ?? .region }

    /// 스튜디오가 이미 떠 있을 때 메뉴/재실행/툴바 "다시 캡처"가 쓰는 공용 진입점.
    func recaptureWithLastMode(fromHotkey: Bool = false) {
        captureScreenshot(mode: screenshotModeForRecapture, fromHotkey: fromHotkey)
    }

    /// 스크린샷 지연/촬영 또는 영역 선택이 진행 중인지(이때 창이 숨겨져 있을 수 있음).
    var isCapturePendingOrSelecting: Bool { isCapturingScreenshot || regionSelector != nil }

    /// 새 스크린샷을 시작할 수 없는 진행 중 작업(녹화·내보내기·영역 선택·다른 캡처)이 있는지.
    var isScreenshotBlockedByActiveWork: Bool {
        isCapturingScreenshot ||
        regionSelector != nil ||
        recorder.isSessionActive ||
        recorder.activeDraft?.isExporting == true
    }

    func captureScreenshot(mode: ScreenshotCaptureMode, fromHotkey: Bool = false) {
        guard !isCapturingScreenshot else { return }

        // 진행 중인 녹화/내보내기/영역 선택은 건드리지 않는다(중단·취소 없음). 안내만 하고 창을 앞에 둔다.
        if isScreenshotBlockedByActiveWork {
            screenshotBannerMessage = "녹화 또는 영역 선택이 진행 중이라 지금은 새 스크린샷을 찍지 않았습니다. 끝난 뒤 다시 시도해 주세요."
            if !(isStudioWindowVisible?() ?? false) { onRestoreWindowAfterCapture?() }
            return
        }
        HanCaptureStudio.shared.dismissRecordingPicker()

        // 기존 캡처/주석은 새 캡처가 성공해 교체될 때까지 그대로 보존한다(확인창 없음).
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            screenshotPermissionMissing = true
            screenshotBannerMessage = "화면 녹화 권한이 필요합니다. 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 HanTool을 허용한 뒤 다시 시도해 주세요."
            selectedTab = .screenshot
            if !(isStudioWindowVisible?() ?? false) { onRestoreWindowAfterCapture?() }
            return
        }

        screenshotPermissionMissing = false
        screenshotBannerMessage = nil
        activeScreenshotMode = mode
        isCapturingScreenshot = true
        refreshDisplays()

        let displayTarget = fromHotkey ? displayUnderCursorOrSelected() : currentSelectedDisplay
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hantool-shot-\(UUID().uuidString).png")

        // 숨김 옵션이 켜져 있고 창이 떠 있을 때만 임시로 숨기고 끝나면 복원한다.
        // 성공하면 숨김 옵션과 관계없이 편집 창을 앞으로 가져온다.
        let currentlyVisible = (isStudioWindowVisible?() ?? false) && hideStudioDuringCapture
        // 한툴 자신의 팝업 메뉴(… 메뉴 등)가 펼쳐져 있으면, 메뉴가 닫히기 전에 모든 화면을 먼저 고정한다.
        let proceed: (HanFrozenScreens?) -> Void = { frozen in
        if currentlyVisible {
            self.onHideWindowForCapture?()
        }

        // 스튜디오 창이 화면에서 완전히 사라진 뒤에 찍어 스튜디오 자신이 캡처에 들어가지 않게 한다.
        let delay: TimeInterval = currentlyVisible ? 0.35 : (frozen != nil ? 0.2 : 0.05)
        let generation = self.screenshotGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == self.screenshotGeneration else { return }
            // 메뉴가 열려 있던 경우: 고정해 둔 화면에서 영역을 고르거나(영역/창) 그대로 쓴다(전체 화면).
            if let frozen, mode != .screen {
                let selector = HanRegionSelectionController()
                self.regionSelector = selector
                selector.selectRegion(backdrops: frozen.images) { [weak self] quartzRect in
                    guard let self else { return }
                    self.regionSelector = nil
                    guard generation == self.screenshotGeneration else { frozen.cleanup(); return }
                    guard let quartzRect, let cropURL = frozen.cropToFile(quartzRect: quartzRect) else {
                        frozen.cleanup()
                        self.isCapturingScreenshot = false
                        self.screenshotBannerMessage = "캡처를 취소했습니다. 기존 편집 내용은 그대로 유지됩니다."
                        if currentlyVisible { self.onRestoreWindowAfterCapture?() }
                        return
                    }
                    self.runScreenshotProcess(executable: "/bin/cp", args: [cropURL.path, tempURL.path], mode: mode,
                                              sourceLabel: "선택한 영역", isInteractive: false, tempURL: tempURL,
                                              displayTarget: displayTarget, currentlyVisible: currentlyVisible,
                                              generation: generation, cleanup: { frozen.cleanup() })
                }
                return
            }
            if let frozen, let url = frozen.writeFullDisplay(forQuartzBounds: displayTarget.quartzBounds) {
                self.runScreenshotProcess(executable: "/bin/cp", args: [url.path, tempURL.path], mode: mode,
                                          sourceLabel: displayTarget.label, isInteractive: false, tempURL: tempURL,
                                          displayTarget: displayTarget, currentlyVisible: currentlyVisible,
                                          generation: generation, cleanup: { frozen.cleanup() })
                return
            }
            frozen?.cleanup()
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
            self.runScreenshotProcess(executable: "/usr/sbin/screencapture", args: args + [tempURL.path], mode: mode,
                                      sourceLabel: sourceLabel, isInteractive: isInteractive, tempURL: tempURL,
                                      displayTarget: displayTarget, currentlyVisible: currentlyVisible,
                                      generation: generation, cleanup: nil)
        }
        }
        // 메뉴가 열려 있었으면(단축키 콜백에서 미리 시작한 고정 포함) 고정이 끝난 뒤에만 메뉴를 닫는다.
        let prefetched = HanFrozenScreens.takePrefetch()
        if prefetched != nil || HanFrozenScreens.isOwnMenuOpen() {
            let startGeneration = screenshotGeneration
            Task { @MainActor [weak self] in
                let raw: HanFrozenScreens.Raw?
                if let prefetched { raw = await prefetched.value } else { raw = await HanFrozenScreens.captureRaw() }
                let frozen = HanFrozenScreens.make(from: raw)
                guard let self, startGeneration == self.screenshotGeneration else { frozen?.cleanup(); return }
                if frozen != nil { HanFrozenScreens.dismissOwnMenu() }
                proceed(frozen)
            }
        } else {
            proceed(nil)
        }
    }

    private func runScreenshotProcess(executable: String, args: [String], mode: ScreenshotCaptureMode,
                                      sourceLabel: String, isInteractive: Bool, tempURL: URL,
                                      displayTarget: RecordingSourceDescriptor, currentlyVisible: Bool,
                                      generation: Int, cleanup: (() -> Void)?) {
        do {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: executable)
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
                    cleanup?()
                    guard let self, generation == self.screenshotGeneration else {
                        // 정리된 세션의 결과: 이번 캡처의 임시 파일만 지우고 UI는 건드리지 않는다.
                        try? FileManager.default.removeItem(at: tempURL)
                        return
                    }
                    if self.activeScreenshotProcess === proc {
                        self.activeScreenshotProcess = nil
                    }
                    self.isCapturingScreenshot = false

                    if let runError {
                        try? FileManager.default.removeItem(at: tempURL)
                        self.screenshotBannerMessage = "캡처 실행 오류(\(runError.localizedDescription)). 기존 편집 내용은 유지됩니다."
                        if currentlyVisible {
                            self.onRestoreWindowAfterCapture?()
                        }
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
                        if currentlyVisible {
                            self.onRestoreWindowAfterCapture?()
                        }
                        return
                    }

                    for oldURL in self.tempScreenshotURLs where oldURL != tempURL {
                        try? fm.removeItem(at: oldURL)
                    }
                    self.tempScreenshotURLs = [tempURL]
                    self.lastScreenshotMode = mode
                    self.editorState.loadCapture(
                        url: tempURL,
                        image: image,
                        sourceLabel: sourceLabel,
                        backingScale: displayTarget.backingScale
                    )
                    self.editorState.copyOriginalPixelsToClipboard(image: image, pngURL: tempURL)
                    self.selectedTab = .screenshot
                    self.onRestoreWindowAfterCapture?()
                }
            }
        }
    }

    @discardableResult
    func openClipboardHistoryImage(_ item: ClipboardItem, from store: ClipboardHistoryStore? = nil) -> Bool {
        let targetStore = store ?? clipboardStore
        guard item.type == .image else { return false }

        let fm = FileManager.default
        guard let sourceURL = targetStore.imageURL(for: item),
              fm.fileExists(atPath: sourceURL.path),
              let imageData = try? Data(contentsOf: sourceURL),
              !imageData.isEmpty,
              let image = NSImage(data: imageData),
              image.size.width > 0,
              image.size.height > 0 else {
            screenshotBannerMessage = "클립보드 기록 이미지를 불러올 수 없습니다. 원본 캐시 파일이 없거나 손상되었습니다."
            return false
        }

        let wasWindowVisible = isStudioWindowVisible?() ?? false
        if hasPreexistingEditorDraft(wasWindowVisible: wasWindowVisible) {
            if !wasWindowVisible {
                selectedTab = .screenshot
                onRestoreWindowAfterCapture?()
            }
            let title = (editorState.hasUnsavedAnnotationChanges || editorState.isCropped || editorState.pendingTextNormalizedPoint != nil)
                ? "저장하지 않은 캡처 편집 내용이 있습니다."
                : "현재 열려 있는 캡처 이미지가 있습니다."
            let confirmed = confirmDiscardIfNeeded(
                title: title,
                message: "클립보드 기록 이미지를 열면 현재 이미지와 주석이 대체됩니다.",
                confirmTitle: "버리고 열기"
            )
            guard confirmed else { return false }
        }

        let ownedTempURL = fm.temporaryDirectory
            .appendingPathComponent("hantool-history-\(UUID().uuidString).png")
        let isSourcePNG = ClipboardHistoryStore.isPNGData(imageData)
        let canonicalPNG: Data? = isSourcePNG ? imageData : ClipboardHistoryStore.encodePNGData(from: image)
        let writeData = canonicalPNG ?? imageData

        do {
            try writeData.write(to: ownedTempURL, options: .atomic)
        } catch {
            screenshotBannerMessage = "클립보드 기록 이미지를 작업용 임시 파일로 열지 못했습니다(\(error.localizedDescription))."
            return false
        }

        for oldURL in tempScreenshotURLs where oldURL != ownedTempURL {
            try? fm.removeItem(at: oldURL)
        }
        tempScreenshotURLs = [ownedTempURL]

        let backingScale: CGFloat
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), image.size.width > 0 {
            backingScale = max(1.0, CGFloat(cg.width) / image.size.width)
        } else {
            backingScale = NSScreen.main?.backingScaleFactor ?? 2.0
        }

        screenshotPermissionMissing = false
        screenshotBannerMessage = nil
        editorState.loadHistoryImage(
            url: ownedTempURL,
            image: image,
            pngData: canonicalPNG,
            item: item,
            backingScale: backingScale
        )
        selectedTab = .screenshot
        onRestoreWindowAfterCapture?()
        return true
    }

    private func hasPreexistingEditorDraft(wasWindowVisible: Bool) -> Bool {
        guard editorState.baseImage != nil else { return false }
        if editorState.hasUnsavedAnnotationChanges || editorState.isCropped || editorState.pendingTextNormalizedPoint != nil {
            return true
        }
        if editorState.openedHistoryItemID == nil && !editorState.hasSavedToFile {
            return !editorState.isCopiedSinceLastEdit || wasWindowVisible
        }
        return false
    }

    func startDisplayRecording() {
        guard !isCapturePendingOrSelecting, !recorder.isSessionActive, recorder.activeDraft?.isExporting != true else { return }
        guard confirmDiscardExistingRecordingDraftIfNeeded(confirmTitle: "버리고 새 녹화") else { return }
        refreshDisplays()
        recorder.startRecording(descriptor: currentSelectedDisplay, requireClickTracking: true)
    }

    func startRegionRecording(restoreStudioOnlyIfWasVisible: Bool? = nil) {
        guard !isCapturePendingOrSelecting, !recorder.isSessionActive, recorder.activeDraft?.isExporting != true else { return }
        guard confirmDiscardExistingRecordingDraftIfNeeded(confirmTitle: "버리고 새 녹화") else { return }
        refreshDisplays()
        let wasVisible = restoreStudioOnlyIfWasVisible ?? (isStudioWindowVisible?() ?? false)
        onHideWindowForCapture?()
        let selector = HanRegionSelectionController()
        regionSelector = selector
        selector.selectRegion { [weak self] quartzRect in
            guard let self else { return }
            self.regionSelector = nil
            guard let quartzRect else {
                if wasVisible {
                    self.onRestoreWindowAfterCapture?()
                }
                return
            }
            let descriptor = RecordingSourceDescriptor(
                label: "지정 영역 (\(Int(quartzRect.width))×\(Int(quartzRect.height)))",
                quartzBounds: quartzRect,
                backingScale: NSScreen.main?.backingScaleFactor ?? 2.0
            )
            self.selectedTab = .recording
            self.onRestoreWindowAfterCapture?()
            self.recorder.startRecording(descriptor: descriptor, requireClickTracking: true)
        }
    }

    func confirmDiscardForExternalRecordingStart() -> Bool {
        confirmDiscardExistingRecordingDraftIfNeeded(confirmTitle: "버리고 새 녹화")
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
        if selectedTab == .screenshot,
           !isCapturingScreenshot,
           regionSelector == nil,
           !recorder.isSessionActive,
           recorder.activeDraft == nil {
            if editorState.baseImage != nil {
                editorState.cancelPendingCrop()
                editorState.cancelPendingText()
                editorState.activeDraft = nil
                editorState.liveMeasurementText = nil
                guard editorState.copyToClipboard() else {
                    return false
                }
            }
            return true
        }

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
        if hasUnsavedOrActiveWork {
            cleanupOnClose()
        }
        return .terminateNow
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
        if let confirmDiscardHandler {
            return confirmDiscardHandler(title, message, confirmTitle)
        }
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
        HanCaptureStudio.shared.dismissRecordingPicker()
        regionSelector?.cancel()
        regionSelector = nil
        if let shotProc = activeScreenshotProcess {
            if shotProc.isRunning {
                shotProc.terminate()
            }
            activeScreenshotProcess = nil
        }
        isCapturingScreenshot = false
        screenshotGeneration += 1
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
    @ObservedObject private var shortcuts = HanCaptureShortcuts.shared
    @State private var showCaptureSettings = false

    init(viewModel: HanCaptureStudioViewModel) {
        self.viewModel = viewModel
        self._recorder = ObservedObject(wrappedValue: viewModel.recorder)
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeader
            Divider()
            if shortcuts.hasUnavailableShortcuts {
                shortcutProblemStrip
                Divider()
            }

            switch viewModel.selectedTab {
            case .screenshot:
                screenshotTabContent
            case .recording:
                recordingTabContent
            }
        }
    }

    private var isRecordingBusy: Bool {
        recorder.phase == .recording || recorder.phase == .pausing || recorder.phase == .finalizing
    }

    private var topHeader: some View {
        HStack(spacing: 12) {
            Picker("작업 모드", selection: $viewModel.selectedTab) {
                ForEach(HanCaptureStudioTab.allCases) { tab in
                    Label(tab.title, systemImage: tab.systemImage).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 200)
            .disabled(isRecordingBusy)

            Spacer(minLength: 8)

            if viewModel.selectedTab == .screenshot {
                HStack(spacing: 8) {
                    Button {
                        viewModel.captureScreenshot(mode: .screen)
                    } label: {
                        Label("전체 화면", systemImage: "macwindow.on.rectangle")
                    }
                    .disabled(viewModel.isCapturingScreenshot)
                    .help("전체 화면 캡처 (⇧⌘3)")

                    Button {
                        viewModel.captureScreenshot(mode: .window)
                    } label: {
                        Label("창 선택", systemImage: "macwindow")
                    }
                    .disabled(viewModel.isCapturingScreenshot)
                    .help("캡처할 창 선택")

                    Button {
                        viewModel.captureScreenshot(mode: .region)
                    } label: {
                        Label("영역 선택", systemImage: "crop")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.isCapturingScreenshot)
                    .help("영역 선택 캡처 (⇧⌘4). 드래그로 영역 선택, Space 키로 창 선택 전환, Esc 취소")
                }
            } else {
                Button {
                    HanCaptureStudio.shared.startRecordingPicker(fromHotkey: false)
                } label: {
                    Label("녹화 선택", systemImage: "record.circle")
                }
                .disabled(recorder.isSessionActive || recorder.activeDraft?.isExporting == true)
                .help("녹화 선택 (⇧⌘5)")
            }

            Button {
                showCaptureSettings.toggle()
            } label: {
                Label("촬영 설정", systemImage: "gearshape")
                    .labelStyle(.iconOnly)
                    .overlay(alignment: .topTrailing) {
                        if shortcuts.hasUnavailableShortcuts {
                            Circle().fill(Color.orange).frame(width: 7, height: 7)
                                .offset(x: 3, y: -3)
                        }
                    }
            }
            .help(shortcuts.hasUnavailableShortcuts ? "촬영 설정 · 일부 단축키를 쓸 수 없습니다" : "촬영 설정: 디스플레이, 창 숨기기, 단축키")
            .accessibilityLabel("촬영 설정")
            .popover(isPresented: $showCaptureSettings, arrowEdge: .bottom) {
                captureSettingsPopover
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var captureSettingsPopover: some View {
        VStack(alignment: .leading, spacing: 14) {
            if viewModel.displays.count > 1 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("디스플레이").font(.caption).foregroundStyle(.secondary)
                    Picker("디스플레이", selection: $viewModel.selectedDisplayIndex) {
                        ForEach(Array(viewModel.displays.enumerated()), id: \.offset) { idx, item in
                            Text(item.label).tag(idx)
                        }
                    }
                    .labelsHidden()
                    .disabled(isRecordingBusy)
                }
            }

            Toggle("촬영 중 창 숨기기", isOn: $viewModel.hideStudioDuringCapture)
                .toggleStyle(.checkbox)
                .help("끄면 촬영 중에도 스튜디오 창이 그대로 보입니다(기본). 켜면 촬영하는 동안만 숨겼다가 복원합니다.")

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("단축키").font(.caption).foregroundStyle(.secondary)
                ForEach(shortcuts.statuses) { item in
                    Button {
                        showCaptureSettings = false
                        shortcuts.trigger(item.action)
                    } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(item.isAvailable ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text("\(item.action.keyDisplay) \(item.action.title)")
                            Spacer(minLength: 8)
                            Text(item.isAvailable ? "사용 가능" : "사용 불가")
                                .font(.caption)
                                .foregroundStyle(item.isAvailable ? Color.secondary : Color.orange)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(item.userStatusDescription)
                }

                if let summary = shortcuts.statusSummaryBanner {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(shortcuts.hasUnavailableShortcuts ? .orange : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button("다시 확인") {
                        shortcuts.refreshRegistration()
                    }
                    if shortcuts.needsPermissionForFallback {
                        Button("손쉬운 사용 설정") {
                            shortcuts.openAccessibilitySettings()
                        }
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    /// 단축키가 실제로 등록되지 않았을 때만 나타나는 안내. 평소에는 촬영 설정 팝오버에서 확인한다.
    private var shortcutProblemStrip: some View {
        HStack(spacing: 10) {
            Image(systemName: "keyboard")
                .foregroundStyle(.orange)
            Text(shortcuts.statusSummaryBanner ?? "일부 단축키를 쓸 수 없습니다. 촬영 버튼으로 바로 실행할 수 있습니다.")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if shortcuts.needsPermissionForFallback {
                Button("손쉬운 사용 설정") {
                    shortcuts.openAccessibilitySettings()
                }
                .controlSize(.small)
            }
            Button("다시 확인") {
                shortcuts.refreshRegistration()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.08))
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

            HanCaptureEditorView(
                state: viewModel.editorState,
                onRecapture: {
                    viewModel.recaptureWithLastMode()
                },
                onClose: {
                    HanCaptureStudio.shared.closeFromEditor()
                },
                onDragSaved: {
                    HanCaptureStudio.shared.hideFromDragSave()
                }
            )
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

// MARK: - Frozen screens (own popup menu support)

/// 한툴 자신의 팝업 메뉴(오른쪽 위 … 메뉴 등)가 펼쳐진 상태에서 캡처 단축키가 눌렸을 때,
/// 메뉴가 닫히기 전에 모든 화면을 먼저 찍어 두는 스냅샷. 이후 영역 선택/전체 화면은 이 이미지를 쓴다.
@MainActor
final class HanFrozenScreens {
    private(set) var images: [CGDirectDisplayID: NSImage] = [:]
    /// 화면 고정본은 메모리에만 둔다(사용하지 않는 화면을 디스크에 쓰지 않는다).
    private var cgImages: [CGDirectDisplayID: CGImage] = [:]
    private var extraFiles: [URL] = []

    /// 자기 프로세스의 팝업 메뉴 창(레이어 101)이 화면에 있는지(어느 스레드에서나 호출 가능).
    nonisolated static func isOwnMenuOpen() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        let pid = ProcessInfo.processInfo.processIdentifier
        let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return list.contains { info in
            (info[kCGWindowOwnerPID as String] as? Int32) == pid
                && (info[kCGWindowLayer as String] as? Int) == menuLayer
        }
    }

    /// 화면 고정본(CGImage)을 스레드 사이로 넘기기 위한 상자.
    struct Raw: @unchecked Sendable { var images: [CGDirectDisplayID: CGImage] }

    private final class Pending: @unchecked Sendable {
        let lock = NSLock()
        var task: Task<Raw?, Never>?
        var startedAt: Date = .distantPast
    }
    private nonisolated static let pending = Pending()

    /// 단축키 이벤트가 앱에 전달되기 전(탭 스레드/Carbon 콜백)에 호출한다.
    /// 자기 메뉴가 열려 있으면 메인 큐/ScreenCaptureKit을 거치지 않고, 백그라운드에서 시스템 screencapture로
    /// 모든 화면을 한 번에 고정한 뒤 메뉴가 남아 있으면 자기 PID로 Esc를 보내 메뉴 추적을 풀어 준다.
    /// 이 함수는 즉시 반환한다(탭 스레드를 막지 않는다). 진행 중이면 중복 시작하지 않는다.
    nonisolated static func prefetchIfOwnMenuOpen() {
        pending.lock.lock()
        defer { pending.lock.unlock() }
        if pending.task != nil, Date().timeIntervalSince(pending.startedAt) < 6 { return }
        guard isOwnMenuOpen() else { return }
        pending.startedAt = Date()
        pending.task = Task.detached(priority: .userInitiated) {
            let raw = await captureRaw()
            if raw != nil {
                // 메인 큐와 무관하게, 고정이 끝난 즉시 메뉴를 닫는다(최대 3회 재시도).
                for _ in 0..<3 {
                    guard isOwnMenuOpen() else { break }
                    dismissOwnMenu()
                    try? await Task.sleep(nanoseconds: 120_000_000)
                }
            }
            return raw
        }
    }

    /// 미리 시작된 고정 작업이 있으면 가져온다(한 번만).
    nonisolated static func takePrefetch() -> Task<Raw?, Never>? {
        pending.lock.lock()
        defer { pending.lock.unlock() }
        let t = pending.task
        pending.task = nil
        return Date().timeIntervalSince(pending.startedAt) < 6 ? t : nil
    }

    /// 시스템 screencapture로 모든 디스플레이를 한 번에 메모리로 고정한다(실패 시 nil → 기존 경로로 폴백).
    /// 임시 파일은 0700 비공개 폴더에만 쓰고 읽자마자 폴더째 삭제한다. 메인 스레드를 쓰지 않는다.
    nonisolated static func captureRaw() async -> Raw? {
        await withCheckedContinuation { (cont: CheckedContinuation<Raw?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: captureRawBlocking()) }
        }
    }

    private nonisolated static func captureRawBlocking() -> Raw? {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0 else { return nil }
        let displays = Array(ids.prefix(Int(count)))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hantool-frozen-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        defer { try? FileManager.default.removeItem(at: dir) }

        let files = displays.indices.map { dir.appendingPathComponent("d\($0).png") }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        proc.arguments = ["-x", "-t", "png"] + files.map(\.path)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do { try proc.run() } catch { return nil }
        if done.wait(timeout: .now() + 8) == .timedOut { proc.terminate(); return nil }
        guard proc.terminationStatus == 0 else { return nil }

        var loaded: [CGImage] = []
        for url in files {
            let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, opts) else { continue }
            loaded.append(img)
        }
        guard !loaded.isEmpty else { return nil }

        // 화면 매칭: 픽셀 크기(모드의 pixelWidth/Height 또는 bounds×배율)가 맞는 이미지를 우선 배정하고,
        // 크기가 같은 화면끼리는 활성 디스플레이 목록 순서를 따른다.
        var remaining = loaded
        var out: [CGDirectDisplayID: CGImage] = [:]
        for id in displays {
            let b = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let pw = mode?.pixelWidth ?? Int(b.width), ph = mode?.pixelHeight ?? Int(b.height)
            if let idx = remaining.firstIndex(where: { abs($0.width - pw) <= 2 && abs($0.height - ph) <= 2 }) {
                out[id] = remaining.remove(at: idx)
            }
        }
        // 크기로 못 찾은 화면은 같은 비율의 남은 이미지로 보충한다.
        for id in displays where out[id] == nil {
            let b = CGDisplayBounds(id)
            if let idx = remaining.firstIndex(where: { abs(CGFloat($0.width) / CGFloat($0.height) - b.width / b.height) < 0.02 }) {
                out[id] = remaining.remove(at: idx)
            }
        }
        return out.isEmpty ? nil : Raw(images: out)
    }

    /// 고정 결과를 편집용 객체로 만든다(메인 액터).
    static func make(from raw: Raw?) -> HanFrozenScreens? {
        guard let raw else { return nil }
        let frozen = HanFrozenScreens()
        for (id, cg) in raw.images {
            frozen.cgImages[id] = cg
            frozen.images[id] = NSImage(cgImage: cg, size: CGDisplayBounds(id).size)
        }
        return frozen.images.isEmpty ? nil : frozen
    }

    /// 화면이 고정된 뒤 메뉴가 아직 열려 있을 때만 닫는다(자기 프로세스에만 Esc를 보낸다).
    nonisolated static func dismissOwnMenu() {
        guard isOwnMenuOpen() else { return }
        let pid = ProcessInfo.processInfo.processIdentifier
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down)?.postToPid(pid)
        }
    }

    /// 해당 디스플레이 전체 고정본을 PNG 파일로 저장한다(선택된 화면만 디스크에 쓴다).
    func writeFullDisplay(forQuartzBounds bounds: CGRect) -> URL? {
        guard let (id, _) = cgImages.first(where: { CGDisplayBounds($0.key).equalTo(bounds) }),
              let img = cgImages[id] else { return nil }
        return writePNG(img)
    }

    /// Quartz 전역 좌표 영역을 해당 디스플레이의 고정 이미지에서 잘라 PNG 파일로 저장한다.
    func cropToFile(quartzRect: CGRect) -> URL? {
        // 선택 영역과 가장 많이 겹치는 디스플레이를 고른다(중심이 경계 밖이어도 처리).
        let best = cgImages.keys.max { a, b in
            let ia = CGDisplayBounds(a).intersection(quartzRect), ib = CGDisplayBounds(b).intersection(quartzRect)
            return ia.width * ia.height < ib.width * ib.height
        }
        guard let id = best, let full = cgImages[id] else { return nil }
        let b = CGDisplayBounds(id)
        let inter = quartzRect.intersection(b)
        guard !inter.isNull, inter.width >= 1, inter.height >= 1 else { return nil }
        let scale = CGFloat(full.width) / b.width
        let local = inter.offsetBy(dx: -b.minX, dy: -b.minY)
        let px = CGRect(x: local.minX * scale, y: local.minY * scale, width: local.width * scale, height: local.height * scale).integral
        guard px.width >= 1, px.height >= 1, let cropped = full.cropping(to: px) else { return nil }
        return writePNG(cropped)
    }

    private func writePNG(_ image: CGImage) -> URL? {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("hantool-frozen-out-\(UUID().uuidString).png")
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        extraFiles.append(out)
        return out
    }

    func cleanup() {
        for url in extraFiles { try? FileManager.default.removeItem(at: url) }
        extraFiles.removeAll(); images.removeAll(); cgImages.removeAll()
    }
}
