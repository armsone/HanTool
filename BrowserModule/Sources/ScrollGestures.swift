import AppKit
import HTTThemeCore
import WebKit

// MARK: - One right-button gesture path for every window of this app

/// Right-button gestures wherever this app can scroll: the main window, settings, tools, sheets, popovers, popup
/// windows and web views. One local (this app only) event monitor recognises and dispatches every gesture, so a drag
/// can never run twice. The right-button press is held back while it may become a gesture and is delivered again when
/// it did not, which keeps the normal context menu.
@MainActor
public final class ScrollGestureCenter {
    public static let shared = ScrollGestureCenter()
    /// Posted (object: the event) for a held-back right press, for monitors that treat any press as user input.
    public static let heldRightMouseDown = Notification.Name("HanToolHeldRightMouseDown")

    /// Set once the browser module exists. Until then the stored gesture settings are read from disk (read only).
    weak var app: AppModel?

    private var monitor: Any?
    private var track: Track?
    private var isReplaying = false

    /// Where a press started: which surface it belongs to and what could be scrolled there.
    private struct Target {
        let surface: MouseGestureSurface
        /// Browser surfaces only: the view the drag must stay inside, the model acted on and its document.
        weak var surfaceView: NSView?
        weak var model: LoginBrowserModel?
        let generation: Int
        let native: NativeScrolls
        weak var web: WKWebView?
        let webProbe: Task<ScrollGestureWeb.Hit, Never>?
    }

    private struct Track {
        let down: NSEvent
        let window: NSWindow
        let target: Target
        /// Window coordinates with y growing downwards, which is what the recognizer reads.
        var points: [CGPoint]
        var trail: GestureTrailView?
    }

    /// Safe to call more than once.
    public func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .rightMouseDragged, .rightMouseUp]) { [weak self] event in
            nonisolated(unsafe) let input = event
            let held = MainActor.assumeIsolated { self.map { $0.handle(input) == nil } ?? false }
            return held ? nil : event
        }
    }

    /// 이 창의 브라우저 모델: ⌘N·탭 분리로 만든 추가 창이면 그 창의 모델, 그 밖에는 주 모델.
    private func appModel(for window: NSWindow?) -> AppModel? {
        #if HTT_HOST
        if let window, let model = BrowserWindowRegistry.shared.model(for: window) { return model }
        #endif
        return app
    }

    private func settings() -> (enabled: Bool, bindings: [MouseGestureBinding]) {
        if let app { return (app.preferences.mouseGesturesEnabled, app.preferences.mouseGestureBindings) }
        return BrowserPreferences.storedGestureSettings(in: AppConfiguration.production().storeDirectory)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        if isReplaying { return event }
        switch event.type {
        case .rightMouseDown:
            return begin(event) ? nil : event
        case .rightMouseDragged:
            guard track != nil, event.window === track?.window else { return event }
            append(event.locationInWindow)
            return nil
        case .rightMouseUp:
            guard let current = track, event.window === current.window else { return event }
            append(event.locationInWindow)
            end(event)
            return nil
        default:
            return event
        }
    }

    private func begin(_ event: NSEvent) -> Bool {
        track?.trail?.removeFromSuperview()
        track = nil
        guard settings().enabled,
              let window = event.window,
              window.attachedSheet == nil,
              NSApp.modalWindow == nil || NSApp.modalWindow === window,
              let target = target(at: event.locationInWindow, in: window) else { return false }
        track = Track(down: event, window: window, target: target, points: [Self.point(event.locationInWindow)])
        NotificationCenter.default.post(name: Self.heldRightMouseDown, object: event)
        return true
    }

    private static func point(_ location: NSPoint) -> CGPoint { CGPoint(x: location.x, y: -location.y) }

    private func append(_ location: NSPoint) {
        guard var current = track, let last = current.points.last else { return }
        let point = Self.point(location)
        guard hypot(point.x - last.x, point.y - last.y) >= 2 else { return }
        current.points.append(point)
        if current.trail == nil, let frame = Self.frameView(current.window),
           hypot(point.x - current.points[0].x, point.y - current.points[0].y) >= 4 {
            let trail = GestureTrailView(frame: frame.bounds)
            frame.addSubview(trail, positioned: .above, relativeTo: nil)
            current.trail = trail
        }
        if let trail = current.trail {
            trail.points = current.points.map { trail.convert(NSPoint(x: $0.x, y: -$0.y), from: nil) }
        }
        track = current
    }

    private static func frameView(_ window: NSWindow) -> NSView? {
        window.contentView?.superview ?? window.contentView
    }

    // MARK: Target under the pointer

    /// nil: nothing here for a gesture, so the press goes on untouched.
    private func target(at location: NSPoint, in window: NSWindow) -> Target? {
        guard let frame = Self.frameView(window),
              let hit = frame.hitTest(frame.superview?.convert(location, from: nil) ?? location) else { return nil }
        // A single-line input keeps its own press. Long multi-line text takes gestures like any scrolling area.
        if (hit as? NSTextView)?.isFieldEditor == true || (hit as? NSTextField)?.isEditable == true { return nil }

        let web = sequence(first: hit, next: \.superview).lazy.compactMap { $0 as? WKWebView }.first
        let native = NativeScrolls(from: hit)
        let browser = browserSurface(at: location, in: window, web: web)
        guard browser != nil || web != nil || !native.isEmpty else { return nil }

        let probe = web.map { view -> Task<ScrollGestureWeb.Hit, Never> in
            let local = view.convert(location, from: nil)
            let zoom = max(0.1, view.pageZoom * view.magnification)
            let point = CGPoint(x: local.x / zoom, y: (view.isFlipped ? local.y : view.bounds.height - local.y) / zoom)
            ScrollGestureWeb.prepare(view.configuration) // for documents loaded from now on
            return Task { @MainActor in await ScrollGestureWeb.probe(view, at: point) }
        }
        return Target(surface: browser?.surface ?? .scrollArea, surfaceView: browser?.view, model: browser?.model,
                      generation: browser?.model.generation ?? 0, native: native, web: web, webProbe: probe)
    }

    /// The visible browser page, start screen or lounge under the pointer. nil elsewhere, so page and tab actions can
    /// never reach a browser that is not what the user is pointing at.
    private func browserSurface(at location: NSPoint, in window: NSWindow, web: WKWebView?)
        -> (surface: MouseGestureSurface, view: NSView, model: LoginBrowserModel)? {
        guard let app = appModel(for: window), isBrowserVisible(app), !(window is NSPanel) else { return nil }
        if let web, web === app.browser.webView, web.url != nil {
            return (.web, web, app.browser)
        }
        for view in BrowserPageGestureHostView.mounted.allObjects
        where view.window === window && view.bounds.contains(view.convert(location, from: nil)) {
            if view.isSurfaceVisible?() == true, let model = view.targetModel?() {
                return (view.surface, view, model)
            }
        }
        return nil
    }

    private func isBrowserVisible(_ app: AppModel) -> Bool {
        #if HTT_HOST
        // 한브라 보기는 다른 도구 화면 뒤에도 남아 있으므로 실제로 보일 때만 브라우저 화면으로 친다(추가 창에는 도구 화면이 없다).
        if !app.isSatellite {
            guard HTDHostExport.shared.hostedToolID == nil, UnifiedNavigationModel.shared.destination == .browser else { return false }
        }
        #endif
        return app.selectedTab == .browser
    }

    // MARK: Release

    private func end(_ up: NSEvent) {
        guard let current = track else { return }
        track = nil
        current.trail?.removeFromSuperview()
        let settings = settings()
        let inside = Self.frameView(current.window).map { $0.bounds.contains($0.convert(up.locationInWindow, from: nil)) } == true
            && current.target.surfaceView.map { $0.bounds.contains($0.convert(up.locationInWindow, from: nil)) } != false
        guard settings.enabled, inside,
              let action = MouseGestureRecognizer.action(points: current.points, bindings: settings.bindings) else {
            replay(current, up: up)
            return
        }
        guard let probe = current.target.webProbe else {
            perform(action, current, web: nil, up: up)
            return
        }
        Task { @MainActor [weak self] in
            let hit = await probe.value
            self?.perform(action, current, web: hit, up: up)
        }
    }

    private func isStillValid(_ current: Track) -> Bool {
        guard current.window.isVisible, current.window.attachedSheet == nil else { return false }
        if current.target.surface != .scrollArea {
            guard let app = appModel(for: current.window), isBrowserVisible(app), let view = current.target.surfaceView, view.window === current.window,
                  let model = current.target.model, model.generation == current.target.generation else { return false }
            if current.target.surface == .web { return app.browser === model && model.webView === view }
            return (view as? BrowserPageGestureHostView)?.isSurfaceVisible?() == true
        }
        return true
    }

    private func perform(_ action: MouseGestureAction, _ current: Track, web: ScrollGestureWeb.Hit?, up: NSEvent) {
        guard settings().enabled, isStillValid(current) else { return }
        let target = current.target
        // A single-line field inside a page keeps its own menu.
        if web?.isTextInput == true { return replay(current, up: up) }
        let inPage = web?.vertical != nil || web?.horizontal != nil
        let blocked = web?.isUnreachable == true
        if target.surface == .scrollArea, !inPage, !blocked, target.native.isEmpty { return replay(current, up: up) }

        let scroll = { (toEnd: Bool) in
            if blocked {
                self.notice("이 삽입 화면은 스크롤할 수 없습니다.", in: current.window)
            } else if let web, let view = target.web, inPage {
                ScrollGestureWeb.scroll(view, web, toEnd: toEnd)
            } else {
                target.native.scroll(toEnd: toEnd)
            }
        }
        switch action {
        case .scrollTop: return scroll(false)
        case .scrollBottom: return scroll(true)
        default: break
        }
        let name = "마우스 제스쳐 '\(action.title)'"
        if target.surface != .scrollArea, let app = appModel(for: current.window), let model = target.model {
            MouseGestureDispatcher.perform(action, on: target.surface, app: app, model: model,
                                           scrollTop: { scroll(false) }, scrollBottom: { scroll(true) })
        } else if !action.isAvailable(on: .scrollArea) {
            notice("\(name): 이 영역에서는 지원하지 않습니다.", in: current.window)
        } else if !openInBrowser(action, from: current.window) {
            notice("\(name): 브라우저 창을 연 뒤에 쓸 수 있습니다.", in: current.window)
        }
    }

    /// App-wide actions drawn outside the browser: bring the browser on screen first, so nothing changes unseen.
    private func openInBrowser(_ action: MouseGestureAction, from window: NSWindow) -> Bool {
        guard let app, let main = app.browserWindow, main.isVisible, main.attachedSheet == nil,
              window.sheetParent == nil, NSApp.modalWindow == nil else { return false }
        if action == .lounge, app.lounge == nil { return false }
        let wasVisible = isBrowserVisible(app)
        if !wasVisible {
            #if HTT_HOST
            UnifiedNavigationModel.shared.navigateTo(destination: .browser, appModel: app, selectTool: { _ in },
                                                     clearTool: { HTDHostExport.shared.clearHostedTool() })
            #else
            app.selectedTab = .browser
            #endif
        }
        if window !== main {
            main.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        switch action {
        case .newTab: app.openExplicitBlankTab()
        case .tabOverview: app.setTabOverviewPresented(true)
        case .favorites: app.selectFavoritesHome()
        case .lounge:
            // A lounge that was only hidden behind another screen is shown, not closed.
            if wasVisible || !app.isLoungePresented { app.toggleLounge() }
        default: return false
        }
        return true
    }

    /// Not a gesture: deliver the held press and release so the normal context menu appears.
    private func replay(_ current: Track, up: NSEvent) {
        // A run-loop block, not the main queue: an open native menu must not hold up the queue behind it.
        nonisolated(unsafe) let held = (current, up)
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                let (current, up) = held
                guard let self, self.track == nil, self.isStillValid(current) else { return }
                self.isReplaying = true
                NSApp.sendEvent(current.down)
                NSApp.sendEvent(up)
                self.isReplaying = false
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func notice(_ text: String, in window: NSWindow) {
        guard let frame = Self.frameView(window) else { return }
        let label = GestureNoticeLabel(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.wantsLayer = true
        label.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        label.layer?.cornerRadius = 7
        let size = label.intrinsicContentSize
        let width = min(frame.bounds.width - 16, size.width + 24), height = size.height + 10
        label.frame = NSRect(x: (frame.bounds.width - width) / 2,
                             y: frame.isFlipped ? frame.bounds.height - height - 24 : 24, width: width, height: height)
        frame.subviews.filter { $0 is GestureNoticeLabel }.forEach { $0.removeFromSuperview() }
        frame.addSubview(label, positioned: .above, relativeTo: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak label] in label?.removeFromSuperview() }
    }
}

private final class GestureNoticeLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class GestureTrailView: NSView {
    var points: [CGPoint] = [] { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let first = points.first, points.count > 1 else { return }
        let path = NSBezierPath()
        path.move(to: first)
        points.dropFirst().forEach { path.line(to: $0) }
        path.lineWidth = 3.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.htt(HTTThemeSnapshot.app.olive, alpha: 0.85).setStroke()
        path.stroke()
    }
}

// MARK: - Native scroll views

/// The deepest scroll view above the pressed view that really overflows, per axis. A region without overflow is
/// skipped in favour of its ancestor; siblings are never touched.
@MainActor
struct NativeScrolls {
    private(set) weak var vertical: NSScrollView?
    private(set) weak var horizontal: NSScrollView?

    var isEmpty: Bool { vertical == nil && horizontal == nil }

    init(from view: NSView) {
        for case let scroll as NSScrollView in sequence(first: view, next: \.superview) {
            if vertical == nil, Self.range(scroll, vertical: true) != nil { vertical = scroll }
            if horizontal == nil, Self.range(scroll, vertical: false) != nil { horizontal = scroll }
        }
    }

    /// Start or end of the vertical region; a place that only scrolls sideways goes to its left or right end.
    func scroll(toEnd: Bool) {
        if let vertical {
            Self.scroll(vertical, vertical: true, toEnd: toEnd, passes: 3)
        } else if let horizontal {
            Self.scroll(horizontal, vertical: false, toEnd: toEnd, passes: 3)
        }
    }

    /// The clip origins at both ends, as the clip view itself limits them (insets and headers included).
    static func range(_ scroll: NSScrollView, vertical: Bool) -> (min: CGFloat, max: CGFloat)? {
        let clip = scroll.contentView
        let limit = { (value: CGFloat) -> CGFloat in
            var bounds = clip.bounds
            if vertical { bounds.origin.y = value } else { bounds.origin.x = value }
            let origin = clip.constrainBoundsRect(bounds).origin
            return vertical ? origin.y : origin.x
        }
        let low = limit(-10_000_000), high = limit(10_000_000)
        return high - low > 1 ? (low, high) : nil
    }

    private static func scroll(_ scroll: NSScrollView, vertical: Bool, toEnd: Bool, passes: Int) {
        guard scroll.window != nil, let range = range(scroll, vertical: vertical) else { return }
        let clip = scroll.contentView
        var origin = clip.bounds.origin
        if vertical {
            origin.y = clip.isFlipped == toEnd ? range.max : range.min
        } else {
            origin.x = toEnd ? range.max : range.min
        }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        // Lazy lists and long text learn their real length only once the far part is laid out.
        guard passes > 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak scroll] in
            if let scroll { Self.scroll(scroll, vertical: vertical, toEnd: toEnd, passes: passes - 1) }
        }
    }
}

// MARK: - Web content (public WebKit only)

/// Finds and scrolls the region under a point inside a web view, through nested elements, shadow trees and frames.
/// Everything runs in an isolated content world that page scripts cannot call into.
@MainActor
public enum ScrollGestureWeb {
    static let world = WKContentWorld.world(name: "HanToolScrollGesture")
    private static let handlerName = "hanToolScrollFrame"

    /// Where the region of each axis lives. `frame == nil` is the main frame.
    struct Place { let frame: WKFrameInfo? }

    struct Hit {
        var vertical: Place?
        var horizontal: Place?
        var isTextInput = false
        /// The point is inside a frame that did not answer; the page around it must not scroll instead.
        var isUnreachable = false
    }

    /// Lets each frame answer "this is me" to its parent, which is how a nested document is reached.
    private static let frameScript = """
    window.addEventListener('message', function (e) {
        var token = e.data && e.data.hanToolScrollFrame;
        if (typeof token !== 'string' || token.length > 64 || e.source !== window.parent) return;
        e.stopImmediatePropagation();
        window.webkit.messageHandlers.\(handlerName).postMessage(token);
    }, true);
    """

    /// Call when a web view is configured (frames loaded earlier cannot be reached). Safe to repeat.
    public static func prepare(_ configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        if !controller.userScripts.contains(where: { $0.source == frameScript }) {
            controller.addUserScript(WKUserScript(source: frameScript, injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false, in: world))
        }
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: world)
        controller.add(FrameRelay.shared, contentWorld: world, name: handlerName)
        // 같은 설정에 붙는 영상 제어 스크립트도 같은 시점에 준비한다. 브라우저·라운지 등이 이 함수를 공통으로 부르므로
        // 설정을 직접 만드는 창도 이 경로를 지나면 된다.
        WebVideoPlayback.prepare(configuration)
    }

    private static let probeScript = """
    const root = document.scrollingElement || document.documentElement;
    let el = document.elementFromPoint(x, y);
    while (el && el.shadowRoot) {
        const inner = el.shadowRoot.elementFromPoint(x, y);
        if (!inner || inner === el) break;
        el = inner;
    }
    const up = n => n.assignedSlot || (n.parentNode && (n.parentNode.nodeType === 11 ? n.parentNode.host
        : n.parentNode.nodeType === 1 ? n.parentNode : null));
    const extra = (e, v) => v ? e.scrollHeight - e.clientHeight : e.scrollWidth - e.clientWidth;
    const overflow = (e, v) => { const s = getComputedStyle(e); return v ? s.overflowY : s.overflowX; };
    const find = v => {
        for (let n = el; n && n !== root && n !== document.documentElement; n = up(n)) {
            const o = overflow(n, v);
            if (extra(n, v) > 1 && (o === 'auto' || o === 'scroll' || o === 'overlay'
                || (n.tagName === 'TEXTAREA' && o !== 'hidden'))) return n;
        }
        if (!root || extra(root, v) <= 1) return null;
        let o = overflow(document.documentElement, v);
        if (o === 'visible' && document.body) o = overflow(document.body, v);
        return o === 'hidden' || o === 'clip' ? null : root;
    };
    window.hanScrollV = find(true);
    window.hanScrollH = find(false);
    const result = {
        v: !!window.hanScrollV, h: !!window.hanScrollH, frame: false,
        input: !!el && (el.tagName === 'SELECT' || (el.tagName === 'INPUT'
            && !['button', 'submit', 'reset', 'checkbox', 'radio', 'image', 'file'].includes(el.type)))
    };
    if (el && (el.tagName === 'IFRAME' || el.tagName === 'FRAME') && el.contentWindow) {
        const box = el.getBoundingClientRect(), style = getComputedStyle(el);
        const sx = el.offsetWidth ? box.width / el.offsetWidth : 1, sy = el.offsetHeight ? box.height / el.offsetHeight : 1;
        result.frame = true;
        result.x = (x - box.left) / sx - el.clientLeft - parseFloat(style.paddingLeft);
        result.y = (y - box.top) / sy - el.clientTop - parseFloat(style.paddingTop);
        el.contentWindow.postMessage({ hanToolScrollFrame: token }, '*');
    }
    return result;
    """

    static func probe(_ webView: WKWebView, at point: CGPoint) async -> Hit {
        await probe(webView, frame: nil, at: point, depth: 0)
    }

    private static func probe(_ webView: WKWebView, frame: WKFrameInfo?, at point: CGPoint, depth: Int) async -> Hit {
        let token = UUID().uuidString
        FrameRelay.shared.expect(token)
        defer { FrameRelay.shared.forget(token) }
        let value = try? await webView.callAsyncJavaScript(
            probeScript, arguments: ["x": point.x, "y": point.y, "token": token], in: frame, contentWorld: world)
        guard let reply = value as? [String: Any] else { return Hit(isUnreachable: true) }

        var hit = Hit()
        if reply["frame"] as? Bool == true {
            if depth < 8, let child = await FrameRelay.shared.frame(for: token, in: webView),
               let x = reply["x"] as? Double, let y = reply["y"] as? Double {
                hit = await probe(webView, frame: child, at: CGPoint(x: x, y: y), depth: depth + 1)
            } else {
                hit.isUnreachable = true
            }
            if hit.isUnreachable || hit.isTextInput { return hit }
        } else {
            hit.isTextInput = reply["input"] as? Bool == true
        }
        // An axis the inner document cannot scroll falls back to the region around it.
        if hit.vertical == nil, reply["v"] as? Bool == true { hit.vertical = Place(frame: frame) }
        if hit.horizontal == nil, reply["h"] as? Bool == true { hit.horizontal = Place(frame: frame) }
        return hit
    }

    static func scroll(_ webView: WKWebView, _ hit: Hit, toEnd: Bool) {
        let vertical = hit.vertical != nil
        guard let place = hit.vertical ?? hit.horizontal else { return }
        // Both signs are clamped by WebKit, which also covers reversed (bottom-anchored or right-to-left) regions.
        let body = """
        const el = vertical ? window.hanScrollV : window.hanScrollH;
        if (!el) return;
        const far = vertical ? el.scrollHeight : el.scrollWidth;
        el.scrollTo({ [vertical ? 'top' : 'left']: toEnd ? far : -far, behavior: 'smooth' });
        """
        webView.callAsyncJavaScript(body, arguments: ["vertical": vertical, "toEnd": toEnd],
                                    in: place.frame, in: world, completionHandler: nil)
    }

    /// Receives the child frames' answers.
    private final class FrameRelay: NSObject, WKScriptMessageHandler {
        static let shared = FrameRelay()
        private var expected: Set<String> = []
        private var arrived: [String: WKScriptMessage] = [:]
        private var waiting: [String: CheckedContinuation<WKScriptMessage?, Never>] = [:]

        func expect(_ token: String) { expected.insert(token) }

        func forget(_ token: String) {
            expected.remove(token)
            arrived[token] = nil
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let token = message.body as? String, expected.contains(token) else { return }
            if let continuation = waiting.removeValue(forKey: token) {
                continuation.resume(returning: message)
            } else {
                arrived[token] = message
            }
        }

        func frame(for token: String, in webView: WKWebView) async -> WKFrameInfo? {
            var message = arrived.removeValue(forKey: token)
            if message == nil {
                message = await withCheckedContinuation { continuation in
                    waiting[token] = continuation
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        self?.waiting.removeValue(forKey: token)?.resume(returning: nil)
                    }
                }
            }
            return message?.webView === webView ? message?.frameInfo : nil
        }
    }
}
