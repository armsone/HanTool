import AppKit
import ApplicationServices

/// Mail 창 기준 상대 위치를 유지하는 비활성 패널. 메시지 내용이나 Mail 도구막대는 변경하지 않는다.
/// 접근성 허용 시 포커스 창을, 그 외에는 공개 창 경계를 사용한다.
@MainActor
final class MailToolbarButton: NSObject, NSWindowDelegate {
    static let shared = MailToolbarButton()
    private static let mailBundleID = "com.apple.mail"
    private let preference = "attachedMailTranslationButton"
    private var timer: Timer?
    private var workspaceObserver: NSObjectProtocol?
    private var panel: NSPanel?
    private var targetFrame: NSRect?
    private let offsetPreference = "mailTranslationButtonWindowOffset"
    private var isDragging = false
    var isEnabled: Bool { UserDefaults.standard.bool(forKey: preference) }

    func enable() {
        let alert = NSAlert()
        alert.messageText = "Mail 창 위에 번역 버튼 표시"
        alert.informativeText = "Mail을 볼 때 화면에 뜨는 별도 번역 버튼입니다. 버튼이나 왼쪽 손잡이를 끌어 위치를 정하면 Mail 창을 따라 함께 움직입니다. Mail의 기본 도구 막대를 바꾸거나 손쉬운 사용 권한을 요청하지 않습니다."
        alert.addButton(withTitle: "버튼 켜기")
        alert.addButton(withTitle: "취소")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        UserDefaults.standard.set(true, forKey: preference)
        start()
    }

    func resumeIfEnabled() { if isEnabled { start() } }
    func disable() {
        UserDefaults.standard.set(false, forKey: preference)
        if let observer = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            workspaceObserver = nil
        }
        stopPolling()
        panel = nil
    }

    private func start() {
        guard workspaceObserver == nil else { return }
        ensurePanel()
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let activatedBundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            MainActor.assumeIsolated {
                self?.handleWorkspaceActivation(bundleID: activatedBundleID)
            }
        }
        handleWorkspaceActivation(bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 98, height: 28),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.title = "Mail 번역 버튼"
        p.delegate = self
        p.isMovable = true
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 98, height: 28))
        let handle = MailTranslationDragHandle(frame: NSRect(x: 0, y: 0, width: 20, height: 28))
        handle.toolTip = "끌어서 번역 버튼 위치 옮기기"
        handle.setAccessibilityLabel("번역 버튼 위치 손잡이")
        handle.beginDrag = { [weak self] in
            guard let self else { return }
            self.isDragging = true
        }
        handle.endDrag = { [weak self] in
            guard let self, let panel = self.panel else { return }
            if let target = self.targetFrame {
                let offset = NSPoint(x: target.maxX - panel.frame.maxX, y: target.maxY - panel.frame.maxY)
                UserDefaults.standard.set(NSStringFromPoint(offset), forKey: self.offsetPreference)
            }
            self.isDragging = false
        }
        content.addSubview(handle)
        let button = MovableMailTranslationButton(title: "번역", image: NSImage(systemSymbolName: "translate", accessibilityDescription: "선택한 메일 번역") ?? NSImage(), target: self, action: #selector(translate))
        button.frame = NSRect(x: 20, y: 0, width: 78, height: 28)
        button.bezelStyle = .rounded
        button.imagePosition = .imageLeading
        button.beginDrag = handle.beginDrag
        button.endDrag = handle.endDrag
        button.toolTip = "클릭: 선택한 메일 번역 · 끌기: 이 버튼 위치 이동"
        button.setAccessibilityIdentifier("mail-translation-overlay-button")
        content.addSubview(button)
        p.contentView = content
        panel = p
    }

    private func handleWorkspaceActivation(bundleID: String?) {
        guard isEnabled else {
            disable()
            return
        }
        let activeBundleID = bundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if activeBundleID == Self.mailBundleID {
            startPolling()
        } else {
            stopPolling()
        }
    }

    private func startPolling() {
        guard isEnabled else { return }
        ensurePanel()
        if timer == nil {
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePosition() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        updatePosition()
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
        targetFrame = nil
        isDragging = false
        panel?.orderOut(nil)
    }

    @objc private func translate() {
        panel?.orderOut(nil)
        AppModel.shared.translateSelectedMail()
    }

    private func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        // 메일 앱이 응답하지 않아도 0.25초 주기 메인 스레드 폴링이 기본 6초 대기에 묶이지 않게 한다.
        AXUIElementSetMessagingTimeout(element, 0.08)
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
        return result
    }
    private func rect(_ element: AXUIElement) -> CGRect? {
        guard let p = value(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = value(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
    private func children(_ element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    private func updatePosition() {
        guard !isDragging else { return }
        guard isEnabled, let panel,
              let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier == Self.mailBundleID else {
            stopPolling()
            return
        }

        var target: NSRect?
        if AXIsProcessTrusted() {
            let app = AXUIElementCreateApplication(front.processIdentifier)
            if let raw = value(app, kAXFocusedWindowAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() {
                let window = raw as! AXUIElement
                // 최소화 또는 확인 시트 표시 중에는 조작 대상을 가리지 않는다.
                if value(window, kAXMinimizedAttribute) as? Bool == true ||
                    children(window).contains(where: { value($0, kAXRoleAttribute) as? String == kAXSheetRole }) {
                    panel.orderOut(nil)
                    return
                }
                if let bounds = rect(window), let height = WindowGeometry.primaryDisplayHeight() {
                    target = NSRect(x: bounds.minX, y: height - bounds.maxY, width: bounds.width, height: bounds.height)
                }
            }
        }
        // Read only Mail's visible window geometry; no title, content, or screenshot.
        if target == nil {
            target = WindowGeometry.otherAppWindows(ownerPID: front.processIdentifier).first?.frame
        }
        guard let target, target.width > 0, target.height > 0,
              let screen = WindowGeometry.screen(mostOverlapping: target) else {
            targetFrame = nil
            panel.orderOut(nil)
            return
        }
        targetFrame = target
        var offset = NSPoint(x: 12, y: 8)
        if let saved = UserDefaults.standard.string(forKey: offsetPreference) {
            let point = NSPointFromString(saved)
            if point.x.isFinite, point.y.isFinite { offset = point }
        } else if let saved = UserDefaults.standard.string(forKey: "mailTranslationButtonManualFrame") {
            // Migrate the former fixed position only when it belongs to this Mail screen.
            let frame = NSRectFromString(saved)
            if frame.width == 98, frame.height == 28,
               screen.visibleFrame.contains(frame), frame.intersects(target) {
                offset = NSPoint(x: target.maxX - frame.maxX, y: target.maxY - frame.maxY)
                UserDefaults.standard.set(NSStringFromPoint(offset), forKey: offsetPreference)
            }
        }
        let area = screen.visibleFrame
        var frame = NSRect(x: target.maxX - offset.x - 98, y: target.maxY - offset.y - 28, width: 98, height: 28)
        // Keep the preferred offset intact even when a smaller screen forces the button inward.
        frame.origin.x = min(max(frame.minX, area.minX), max(area.minX, area.maxX - frame.width))
        frame.origin.y = min(max(frame.minY, area.minY), max(area.minY, area.maxY - frame.height))
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        panel.orderFrontRegardless()
    }

}


/// Moves only this application's own panel; does not inspect another window.
private final class MailButtonDrag {
    private var mouse: NSPoint?
    private var origin = NSPoint.zero
    func begin(_ window: NSWindow?) {
        guard let window else { return }
        mouse = NSEvent.mouseLocation
        origin = window.frame.origin
    }
    func move(_ window: NSWindow?) {
        guard let mouse, let window else { return }
        let now = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(x: origin.x + now.x - mouse.x, y: origin.y + now.y - mouse.y))
    }
    func end() { mouse = nil }
}

private final class MailTranslationDragHandle: NSView {
    var beginDrag: (() -> Void)?
    var endDrag: (() -> Void)?
    private let drag = MailButtonDrag()
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) { beginDrag?(); drag.begin(window) }
    override func mouseDragged(with event: NSEvent) { drag.move(window) }
    override func mouseUp(with event: NSEvent) { drag.move(window); drag.end(); endDrag?() }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.setFill()
        for y in [CGFloat(9), CGFloat(14), CGFloat(19)] {
            NSBezierPath(ovalIn: NSRect(x: 8, y: y - 1, width: 3, height: 3)).fill()
        }
    }
}

private final class MovableMailTranslationButton: NSButton {
    var beginDrag: (() -> Void)?
    var endDrag: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let startMouse = NSEvent.mouseLocation
        let startOrigin = window.frame.origin
        var moved = false
        // NSButton's default tracking consumes dragged events. Track this exact
        // button ourselves so an ordinary drag moves it and a click translates.
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let now = NSEvent.mouseLocation
            let dx = now.x - startMouse.x
            let dy = now.y - startMouse.y
            if !moved && hypot(dx, dy) >= 4 {
                moved = true
                beginDrag?()
            }
            if moved {
                window.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy))
            }
            if next.type == .leftMouseUp {
                if moved { endDrag?() }
                else if let action, bounds.contains(convert(next.locationInWindow, from: nil)) {
                    NSApp.sendAction(action, to: target, from: self)
                }
                break
            }
        }
    }
}
