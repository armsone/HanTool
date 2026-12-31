import SwiftUI
import AppKit

#if HTT_HOST

/// 열려 있는 한브라 창(주 작업 창 + ⌘N·탭 분리로 만든 추가 창)의 목록과 열린 순서.
/// 닫힌 창은 닫는 순간 빠지고, 다시 열리면 새 순서를 받는다. 두 번 누르기 단축키가 "가장 나중에 연 창"과
/// "가장 먼저 연 창"을 고를 때 이 순서만 본다(어느 창이 앞에 있는지·키보드 포커스와 무관).
@MainActor
final class BrowserWindowRegistry {
    static let shared = BrowserWindowRegistry()

    struct Entry {
        weak var window: NSWindow?
        weak var model: AppModel?
        let isPrimary: Bool
        let sequence: Int
    }

    private var entries: [Entry] = []
    private var nextSequence = 1

    /// 창이 열렸다고 알린다. 이미 열린 것으로 올라 있으면 순서를 바꾸지 않는다.
    func noteOpened(window: NSWindow, model: AppModel, isPrimary: Bool) {
        prune()
        guard !entries.contains(where: { $0.window === window }) else { return }
        entries.append(Entry(window: window, model: model, isPrimary: isPrimary, sequence: nextSequence))
        nextSequence += 1
    }

    func noteClosed(window: NSWindow) {
        entries.removeAll { $0.window == nil || $0.window === window }
    }

    private func prune() {
        entries.removeAll { $0.window == nil }
    }

    /// 열린 창, 연 순서대로.
    var openEntries: [Entry] {
        prune()
        return entries.sorted { $0.sequence < $1.sequence }
    }

    func model(for window: NSWindow?) -> AppModel? {
        guard let window else { return nil }
        return entries.first { $0.window === window }?.model
    }

    func isPrimary(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return entries.first { $0.window === window }?.isPrimary == true
    }

    /// 두 번 누르기로 호출할 창: 기본은 가장 나중에 연 창, `oldestFirst` 면 가장 먼저 연 창. 열린 창이 없으면 nil.
    func invocationTarget(oldestFirst: Bool) -> Entry? {
        let open = openEntries.filter { $0.model?.webAppID == nil }   // 웹 앱 전용 창은 호출 대상이 아니다.
        return oldestFirst ? open.first : open.last
    }
}

/// 웹 앱 전용 창. ⌘L 로 숨겨 둔 주소줄·도구 줄을 잠시 보이거나 다시 숨기고, ⌘T 는 무시한다.
private final class WebAppWindow: NSWindow {
    weak var model: AppModel?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if AppModel.isCommandKey(event, keyCode: 17, character: "t") { return true }   // 17 = T
        if AppModel.isCommandKey(event, keyCode: 37, character: "l"), let model {   // 37 = L (입력 언어와 무관)
            model.requestAddressFocus(for: model.browser, isExplicit: true)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// ⌘N·탭 분리로 만드는 추가 브라우저 창을 만들고 닫는다. 창마다 `AppModel(satelliteOf:)` 하나를 갖고,
/// 서비스(대기열·연결 도움·로그인 세션·기록·확장·플래너)는 주 모델의 것을 그대로 쓴다.
@MainActor
final class BrowserWindowManager: NSObject, NSWindowDelegate {
    static let shared = BrowserWindowManager()

    private struct Hosted {
        let window: NSWindow
        let model: AppModel
    }
    private var hosted: [ObjectIdentifier: Hosted] = [:]

    /// 새 브라우저 창을 연다. `moved` 가 있으면 그 탭(웹뷰·기록·로그인 그대로)이 첫 탭이 되고, 없으면 새 창 시작 화면이다.
    /// `anchor` 는 창을 놓을 화면 좌표(탭을 끌어 놓은 자리), 없으면 지금 앞의 한브라 창 옆에 조금 어긋나게 둔다.
    @discardableResult
    func openWindow(adopting moved: AppModel.TransferredTab? = nil,
                    anchor: NSPoint? = nil,
                    basedOn baseWindow: NSWindow? = nil,
                    urls: [URL] = [],
                    activating: Bool = true,
                    webApp: (id: UUID, name: String)? = nil) -> AppModel {
        let host = HTDHostExport.shared
        let primary = host.appModel
        // 저장된 탭이 아직 주 창에 되살아나기 전이면 먼저 되살려, 이후 저장이 그 탭을 덮어쓰지 않게 한다.
        // 웹 앱 전용 창은 추가 창 저장에서 빠지므로 되살리지 않는다(저장된 탭은 주 창이 나올 때까지 그대로 남는다).
        if webApp == nil { primary.restoreBrowserSessionIfNeeded() }

        let model = AppModel(satelliteOf: primary, adopting: moved?.tab)
        if let moved { model.finishAdoptingFirstTab(moved) }
        if let webApp {
            model.webAppID = webApp.id
            model.browser.skipStartPage = true
            model.clearAddressFocusRequest()   // 새 창의 주소 입력 요청으로 도구 줄이 뜨지 않게 한다.
        }

        let appearance = host.appearance
        let root = SatelliteBrowserRootView(appModel: model)
            .environmentObject(appearance)
            .modifier(AppearanceThemingModifier(appearance: appearance))
        let controller = NSHostingController(rootView: root)

        let base = baseWindow ?? NSApp.keyWindow.flatMap { BrowserWindowRegistry.shared.model(for: $0) != nil ? $0 : nil }
            ?? BrowserWindowRegistry.shared.openEntries.last?.window
        var size = base.map { $0.contentRect(forFrameRect: $0.frame).size } ?? NSSize(width: 1040, height: 760)
        size.width = max(size.width, 780)
        size.height = max(size.height, 560)

        let content = NSRect(origin: .zero, size: size)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        // NSWindow 초기화는 required 가 아니라 형식 값으로 만들 수 없어 각각 만든다.
        let window: NSWindow = webApp == nil
            ? NSWindow(contentRect: content, styleMask: style, backing: .buffered, defer: false)
            : WebAppWindow(contentRect: content, styleMask: style, backing: .buffered, defer: false)
        (window as? WebAppWindow)?.model = model
        window.contentViewController = controller
        window.title = webApp?.name ?? "한툴 브라우저"
        window.identifier = NSUserInterfaceItemIdentifier("htt-browser-window")
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 640, height: 420)
        window.setContentSize(size)
        window.delegate = self

        let frameHeight = window.frame.height
        let desiredOrigin: NSPoint?
        let referencePoint: NSPoint
        if let anchor {
            desiredOrigin = NSPoint(x: anchor.x - 120, y: anchor.y - frameHeight + 24)
            referencePoint = anchor
        } else if let base {
            desiredOrigin = NSPoint(x: base.frame.minX + 28, y: base.frame.maxY - frameHeight - 28)
            referencePoint = NSPoint(x: base.frame.midX, y: base.frame.midY)
        } else {
            desiredOrigin = nil
            referencePoint = NSEvent.mouseLocation
        }
        let screen = NSScreen.screens.first { $0.frame.contains(referencePoint) } ?? NSScreen.main
        if let desiredOrigin, let visible = screen?.visibleFrame {
            window.setFrame(Self.clamp(NSRect(origin: desiredOrigin, size: window.frame.size), into: visible), display: false)
        } else {
            window.center()
        }
        if let webApp { window.setFrameAutosaveName("webapp-" + webApp.id.uuidString) }   // 앱마다 창 위치·크기를 기억한다.

        model.browserWindow = window
        model.onRequestWindowClose = { [weak window] in window?.performClose(nil) }
        hosted[ObjectIdentifier(window)] = Hosted(window: window, model: model)
        BrowserWindowRegistry.shared.noteOpened(window: window, model: model, isPrimary: false)

        if activating {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        if !urls.isEmpty { model.openExternalURLs(urls.map(\.absoluteString)) }
        return model
    }

    /// 지난 종료 때 저장된 추가 창 하나를 되살린다(창 앞으로 가져오지 않고 탭만 되살린다).
    func openRestoredWindow(entries: [BrowserSession.Tab], active: Int) {
        let model = openWindow(activating: false)
        model.restoreSatelliteSession(entries: entries, active: active)
    }

    private static func clamp(_ frame: NSRect, into visible: NSRect) -> NSRect {
        var result = frame
        result.size.width = min(result.width, visible.width)
        result.size.height = min(result.height, visible.height)
        result.origin.x = min(max(result.origin.x, visible.minX), visible.maxX - result.width)
        result.origin.y = min(max(result.origin.y, visible.minY), visible.maxY - result.height)
        return result
    }

    /// 앱 종료 때: 추가 창의 탭 웹뷰와 진행 중인 로딩을 정리한다(저장은 그 전에 주 모델이 모든 창의 탭을 한 번에 했다).
    func shutdownAdditionalWindows() {
        for entry in Array(hosted.values) {
            entry.model.satelliteWindowDidClose()
        }
        hosted.removeAll()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let entry = hosted.removeValue(forKey: ObjectIdentifier(window)) else { return }
        BrowserWindowRegistry.shared.noteClosed(window: window)
        entry.model.onRequestWindowClose = nil
        entry.model.satelliteWindowDidClose()
        // 닫힌 창이 뷰 계층을 붙들고 있지 않게 다음 턴에 내용 컨트롤러를 뗀다.
        DispatchQueue.main.async { window.contentViewController = nil }
    }
}

// MARK: - 탭 줄 드래그(정렬·다른 창으로 이동·새 창으로 분리)

/// 탭 하나의 화면 자리를 알려 주는 투명 NSView. 마우스를 가로채지 않는다(탭 선택·닫기 단추는 그대로 동작).
final class BrowserTabDragProbeView: NSView {
    var tabID: UUID?
    weak var model: AppModel?
    var title: String = ""

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        MainActor.assumeIsolated {
            if window != nil { BrowserTabDragCoordinator.shared.register(self) }
            else { BrowserTabDragCoordinator.shared.unregister(self) }
        }
    }
}

struct BrowserTabDragProbe: NSViewRepresentable {
    let appModel: AppModel
    let tab: LoginBrowserModel

    func makeNSView(context: Context) -> BrowserTabDragProbeView {
        let view = BrowserTabDragProbeView()
        configure(view)
        return view
    }

    func updateNSView(_ nsView: BrowserTabDragProbeView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: BrowserTabDragProbeView) {
        view.tabID = tab.tabID
        view.model = appModel
        view.title = tab.tabTitle
    }
}

/// 탭을 마우스로 끌면 시작하는 드래그를 맡는다.
/// - 같은 창의 탭 줄 안에 놓으면 순서만 바꾼다(정렬).
/// - 다른 브라우저 창 위에 놓으면 그 창으로 탭을 옮긴다(웹뷰·기록·로그인 유지).
/// - 어느 브라우저 창도 아닌 곳에 놓으면 새 창으로 분리한다.
/// - Esc로 취소하거나 같은 창의 탭 줄 밖(자기 내용 위)에 놓으면 아무것도 바꾸지 않는다.
/// 이동은 "받을 수 있는지 확인 → 원래 창에서 떼기 → 곧바로 붙이기"를 한 번의 동기 처리로 하므로 중간에 탭이 사라지지 않는다.
@MainActor
final class BrowserTabDragCoordinator: NSObject, NSDraggingSource {
    static let shared = BrowserTabDragCoordinator()
    static let pasteboardType = NSPasteboard.PasteboardType("com.hanstree.hantool.browser-tab")

    private struct WeakProbe { weak var view: BrowserTabDragProbeView? }
    private var probes: [WeakProbe] = []
    private var monitor: Any?
    private var pending: (probe: BrowserTabDragProbeView, startScreen: NSPoint)?
    private struct ActiveDrag {
        let tabID: UUID
        weak var model: AppModel?
        weak var window: NSWindow?
    }
    private var active: ActiveDrag?
    private static let dragThreshold: CGFloat = 6
    /// 탭 오른쪽 끝의 닫기 단추 자리(여기서 시작한 끌기는 탭 끌기가 아니다).
    private static let closeButtonReserve: CGFloat = 30

    func register(_ view: BrowserTabDragProbeView) {
        probes.removeAll { $0.view == nil || $0.view === view }
        probes.append(WeakProbe(view: view))
        installMonitorIfNeeded()
    }

    func unregister(_ view: BrowserTabDragProbeView) {
        probes.removeAll { $0.view == nil || $0.view === view }
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated { self.handle(event) }
        }
    }

    private func probe(at event: NSEvent) -> BrowserTabDragProbeView? {
        guard let window = event.window else { return nil }
        for entry in probes {
            guard let view = entry.view, view.window === window, view.tabID != nil else { continue }
            let local = view.convert(event.locationInWindow, from: nil)
            guard view.visibleRect.contains(local), view.bounds.contains(local) else { continue }
            if local.x > view.bounds.maxX - Self.closeButtonReserve { continue }
            return view
        }
        return nil
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .leftMouseDown:
            pending = nil
            guard active == nil, event.clickCount == 1,
                  event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                  let view = probe(at: event) else { return event }
            pending = (view, NSEvent.mouseLocation)
            return event
        case .leftMouseDragged:
            guard let pending, active == nil else { return event }
            let now = NSEvent.mouseLocation
            guard hypot(now.x - pending.startScreen.x, now.y - pending.startScreen.y) >= Self.dragThreshold else { return event }
            self.pending = nil
            beginDrag(from: pending.probe, event: event)
            return event
        case .leftMouseUp:
            pending = nil
            return event
        default:
            return event
        }
    }

    private func beginDrag(from probe: BrowserTabDragProbeView, event: NSEvent) {
        guard let tabID = probe.tabID, let model = probe.model, model.canGiveTab(tabID) else { return }
        let item = NSPasteboardItem()
        item.setString(tabID.uuidString, forType: Self.pasteboardType)
        let dragging = NSDraggingItem(pasteboardWriter: item)
        let image = Self.dragImage(title: probe.title)
        let local = probe.convert(event.locationInWindow, from: nil)
        dragging.setDraggingFrame(NSRect(x: local.x - image.size.width / 2, y: local.y - image.size.height / 2,
                                         width: image.size.width, height: image.size.height), contents: image)
        active = ActiveDrag(tabID: tabID, model: model, window: probe.window)
        let session = probe.beginDraggingSession(with: [dragging], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
        session.draggingFormation = .none
    }

    private static func dragImage(title: String) -> NSImage {
        let text = title.isEmpty ? "새 탭" : String(title.prefix(30))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let size = NSSize(width: min(240, max(90, attributed.size().width + 28)), height: 28)
        return NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
            NSColor.windowBackgroundColor.withAlphaComponent(0.96).setFill()
            path.fill()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 1
            path.stroke()
            attributed.draw(in: NSRect(x: 14, y: (rect.height - attributed.size().height) / 2,
                                       width: rect.width - 28, height: attributed.size().height))
            return true
        }
    }

    // MARK: NSDraggingSource

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    nonisolated func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        MainActor.assumeIsolated { self.finishDrag(operation: operation) }
    }

    // MARK: 놓은 자리에 따른 처리

    private func finishDrag(operation: NSDragOperation) {
        guard let drag = active else { return }
        active = nil
        // Esc 로 취소하면 마우스 단추는 아직 눌린 채로 세션만 끝난다. 아무것도 바꾸지 않는다.
        guard NSEvent.pressedMouseButtons & 1 == 0, operation.isEmpty,
              let source = drag.model, let sourceWindow = drag.window,
              source.canGiveTab(drag.tabID) else { return }
        let point = NSEvent.mouseLocation

        // 앞에 있는 한브라 창부터 놓은 자리를 포함하는 창을 찾는다.
        let targetWindow = NSApp.orderedWindows.first { window in
            window.isVisible && !window.isMiniaturized && window.frame.contains(point)
                && BrowserWindowRegistry.shared.model(for: window) != nil
        }

        if let targetWindow, targetWindow === sourceWindow {
            if isInTabStrip(point, of: sourceWindow) { reorder(drag.tabID, in: source, window: sourceWindow, at: point) }
            return
        }
        if let targetWindow, let target = BrowserWindowRegistry.shared.model(for: targetWindow) {
            move(drag.tabID, from: source, to: target, targetWindow: targetWindow)
            return
        }
        detach(drag.tabID, from: source, sourceWindow: sourceWindow, at: point)
    }

    /// 놓은 자리가 창 윗줄(제목줄·탭 줄)인지.
    private func isInTabStrip(_ point: NSPoint, of window: NSWindow) -> Bool {
        let bandHeight = max(window.frame.height - window.contentLayoutRect.height, 40)
        return point.y >= window.frame.maxY - bandHeight - 4
    }

    private func reorder(_ tabID: UUID, in model: AppModel, window: NSWindow, at point: NSPoint) {
        let others = probes.compactMap(\.view).filter { $0.window === window && $0.model === model && $0.tabID != tabID }
        let frames = others.compactMap { view -> CGFloat? in
            guard let viewWindow = view.window else { return nil }
            return viewWindow.convertToScreen(view.convert(view.bounds, to: nil)).midX
        }
        let index = frames.filter { $0 < point.x }.count
        model.reorderTab(tabID, toIndex: index)
    }

    private func move(_ tabID: UUID, from source: AppModel, to target: AppModel, targetWindow: NSWindow) {
        // 받을 수 있는지 먼저 확인하고(자리·플래너 탭 등), 안 되면 원래 창에 그대로 둔다.
        guard source.canGiveTab(tabID), target.canReceiveTransferredTab else {
            NSSound.beep()
            return
        }
        let closeSourceAfter = source.isSatellite && source.pageTabs.count == 1
        guard let moved = source.takeTabForTransfer(tabID) else { return }
        target.adoptTransferredTab(moved)
        if !target.isSatellite { HTDHostExport.shared.revealBrowserForTransferredTab() }
        if targetWindow.isMiniaturized { targetWindow.deminiaturize(nil) }
        targetWindow.makeKeyAndOrderFront(nil)
        if closeSourceAfter { source.onRequestWindowClose?() }
    }

    private func detach(_ tabID: UUID, from source: AppModel, sourceWindow: NSWindow, at point: NSPoint) {
        // 추가 창의 하나뿐인 탭을 떼면 창이 두 개가 되는 대신 그 창을 놓은 자리로 옮긴다.
        if source.isSatellite && source.pageTabs.count <= 1 {
            sourceWindow.setFrameOrigin(NSPoint(x: point.x - 120, y: point.y - sourceWindow.frame.height + 24))
            return
        }
        guard let moved = source.takeTabForTransfer(tabID) else { return }
        BrowserWindowManager.shared.openWindow(adopting: moved, anchor: point, basedOn: sourceWindow)
    }
}

#endif
