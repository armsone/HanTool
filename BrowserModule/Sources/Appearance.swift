import SwiftUI
import AppKit
import Combine
import HTTThemeCore

// MARK: - 병기스타일 테마 (byungki-style-theme)

/// The persisted choice. `auto` follows this Mac's OS appearance: light -> `light`, dark -> `night`.
enum ThemeChoice: String, CaseIterable {
    case auto, light, night, ultron

    var label: String {
        switch self {
        case .auto: return "자동"
        case .light: return "라이트"
        case .night: return "나이트"
        case .ultron: return "울트론"
        }
    }

    var next: ThemeChoice {
        switch self {
        case .light: return .night
        case .night: return .ultron
        case .auto, .ultron: return .light
        }
    }

    func resolved(systemIsDark: Bool) -> Palette {
        switch self {
        case .auto: return HTTThemeCenter.autoPalette(systemIsDark: systemIsDark) == .light ? .light : .night
        case .light: return .light
        case .night: return .night
        case .ultron: return .ultron
        }
    }

    /// Stored value → choice. Legacy `friday`/`medium` → `light`, `jarvis`/`dark` → `night`; unknown → `auto`.
    static func fromStored(_ raw: String?) -> (choice: ThemeChoice, migrated: Bool) {
        guard let raw = raw else { return (.auto, false) }
        if let c = ThemeChoice(rawValue: raw) { return (c, false) }
        switch raw {
        case "friday", "medium": return (.light, true)
        case "jarvis", "dark": return (.night, true)
        default: return (.auto, true)
        }
    }
}

/// Exact token values of the reference palette table.
struct Palette: Equatable {
    let id: String
    let isDark: Bool
    let bg, card, surface, surface2, text, text2, muted, border, border2: UInt32
    let accent, accentStrong, accentSoft, onAccent, warn, warnSoft, warnInk, danger, dangerSoft: UInt32

    init(_ t: HTTPaletteTokens) {
        id = t.id.rawValue
        isDark = t.isDark
        bg = t.paper; card = t.card; surface = t.surface; surface2 = t.surface2
        text = t.ink; text2 = t.ink2; muted = t.muted; border = t.line; border2 = t.line2
        accent = t.olive; accentStrong = t.oliveDeep; accentSoft = t.oliveSoft; onAccent = t.onAccent
        warn = t.orange; warnSoft = t.orangeSoft; warnInk = t.warnInk; danger = t.red; dangerSoft = t.redSoft
    }

    // 색 값은 HTTThemeCore의 공용 팔레트 하나에서만 온다.
    static let light = Palette(HTTPaletteTokens.light)
    static let night = Palette(HTTPaletteTokens.night)
    static let ultron = Palette(HTTPaletteTokens.ultron)
}
extension Palette {
    static func color(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255,
              blue: Double(hex & 0xff) / 255, opacity: 1)
    }
    static func nsColor(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }

    var bgColor: Color { Self.color(bg) }
    var cardColor: Color { Self.color(card) }
    var surfaceColor: Color { Self.color(surface) }
    var surface2Color: Color { Self.color(surface2) }
    var textColor: Color { Self.color(text) }
    var text2Color: Color { Self.color(text2) }
    var mutedColor: Color { Self.color(muted) }
    var borderColor: Color { Self.color(border) }
    var border2Color: Color { Self.color(border2) }
    var accentColor: Color { Self.color(accent) }
    var accentStrongColor: Color { Self.color(accentStrong) }
    var accentSoftColor: Color { Self.color(accentSoft) }
    var onAccentColor: Color { Self.color(onAccent) }
    var warnColor: Color { Self.color(warn) }
    var warnSoftColor: Color { Self.color(warnSoft) }
    var warnInkColor: Color { Self.color(warnInk) }
    var dangerColor: Color { Self.color(danger) }
    var dangerSoftColor: Color { Self.color(dangerSoft) }
    var tokens: HTTPaletteTokens { (HTTPaletteID(rawValue: id) ?? .light).tokens }
    var successColor: Color { Self.color(tokens.success) }
}

private struct PaletteKey: EnvironmentKey {
    static let defaultValue: Palette = .light
}

extension EnvironmentValues {
    var bkPalette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }
}

/// Browser-side view of the theme. The production configuration mirrors the app-wide `HTTThemeCenter` (this Mac's
/// choice and the signed-in account's theme); isolated runs keep a private in-memory choice and never touch it.
@MainActor
final class AppearanceStore: ObservableObject {
    static let defaultsKey = "byungkiTheme"

    @Published private(set) var choice: ThemeChoice = .auto
    @Published private(set) var sharedPaletteID: HTTPaletteID = .light
    /// System appearance for external third-party WKWebView.
    @Published private(set) var systemIsDark: Bool = false
    private let center: HTTThemeCenter?
    private var centerObservation: AnyCancellable?
    private var standaloneObserver: AnyCancellable?
    private var systemAppearanceObserver: AnyCancellable?

    var palette: Palette {
        guard let center else { return choice.resolved(systemIsDark: HTTThemeCenter.systemPrefersDark()) }
        // 공용 원본의 현재 값을 직접 읽는다. `auto`는 현재 OS 밝기로 계산된다.
        return Palette(center.paletteID.tokens)
    }

    /// 로그인한 계정 상태 안내(메뉴 표시용). 격리 실행에서는 없다.
    var accountStatusText: String? { center?.status.label }

    init(persists: Bool = AppConfiguration.production().usesUserDefaults) {
        center = persists ? HTTThemeCenter.shared : nil
        syncFromCenter()
        centerObservation = NotificationCenter.default.publisher(for: HTTThemeCenter.didChangeNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.syncFromCenter() } }
        startObservingSystem()
    }

    private func syncFromCenter() {
        guard let center else { return }
        let next = ThemeChoice(rawValue: center.selection.rawValue) ?? .auto
        if choice != next { choice = next }
        if sharedPaletteID != center.paletteID { sharedPaletteID = center.paletteID }
    }

    /// Refreshes the OS-following auto palette and tracks
    /// system appearance for external third-party WKWebView.
    func startObservingSystem() {
        center?.refreshAutoPalette()
        refreshSystemIsDark()
        if systemAppearanceObserver == nil {
            systemAppearanceObserver = NSApplication.shared.publisher(for: \.effectiveAppearance)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.refreshSystemIsDark()
                        self?.center?.refreshAutoPalette()
                    }
                }
        }
        guard center == nil, standaloneObserver == nil else { return }
        standaloneObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refreshSystemIsDark()
                    if self.choice == .auto { self.objectWillChange.send() }
                }
            }
    }

    private func refreshSystemIsDark() {
        let isDark = HTTThemeCenter.systemPrefersDark()
        if systemIsDark != isDark { systemIsDark = isDark }
    }

    /// 사용자가 직접 고른 경우에만 호출한다(로그인 상태면 계정에 저장한다).
    func select(_ choice: ThemeChoice) {
        guard let center else { self.choice = choice; return }
        center.select(HTTThemeSelection(rawValue: choice.rawValue) ?? .auto)
    }

    func cycle() { select(choice.next) }
}

// MARK: - Applying the palette

extension View {
    /// Palette tokens for text/tint/environment plus the matching native control appearance for the hosting window.
    func byungkiThemed(_ palette: Palette) -> some View {
        self
            .environment(\.bkPalette, palette)
            .environment(\.httPalette, palette.tokens)
            // Primary only (foregroundColor): a two-level foregroundStyle(text, muted) makes native .bordered/Menu bezels
            // fill with the muted secondary level (solid dark gray / brown on 라이트·프라이데이). Secondary text falls
            // back to the system secondary for the colorScheme set below.
            .foregroundColor(palette.textColor)
            .tint(palette.accentColor)
            // Drives SwiftUI's colorScheme (adaptive Color.secondary, Divider, system alerts, sheets) from the palette
            // instead of the OS setting; the bridge below still sets the NSWindow side.
            .preferredColorScheme(palette.isDark ? .dark : .light)
            .background(WindowAppearanceBridge(palette: palette))
    }
}

/// Sets the hosting window's NSAppearance (aqua / darkAqua) so native controls stay readable on the palette.
struct WindowAppearanceBridge: NSViewRepresentable {
    let palette: Palette

    final class BridgeView: NSView {
        var palette: Palette = .light
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            guard let window = window else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self, weak window] in
                guard let self = self, let targetWindow = window, self.window === targetWindow else { return }
                self.apply()
            }
        }
        func apply() {
            guard let window = window else { return }
            let name: NSAppearance.Name = palette.isDark ? .darkAqua : .aqua
            if window.appearance?.name != name { window.appearance = NSAppearance(named: name) }
            window.backgroundColor = Palette.nsColor(palette.bg)
        }
    }

    func makeNSView(context: Context) -> BridgeView {
        let v = BridgeView()
        v.palette = palette
        return v
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        nsView.palette = palette
        nsView.apply()
    }
}

/// Filled accent button using `accent` / `onAccent` (system prominent buttons always draw white text, which is
/// unreadable on the light cyan of 자비스).
struct BKProminentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyledBody(configuration: configuration)
    }

    private struct StyledBody: View {
        let configuration: Configuration
        @Environment(\.bkPalette) private var palette
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.controlSize) private var controlSize

        var body: some View {
            let small = controlSize == .small || controlSize == .mini
            configuration.label
                .font(.system(size: small ? 11 : 13, weight: .semibold))
                .foregroundStyle(palette.onAccentColor)
                .padding(.horizontal, small ? 8 : 10)
                .padding(.vertical, small ? 2 : 4)
                .background(
                    RoundedRectangle(cornerRadius: small ? 5 : 6)
                        .fill(configuration.isPressed ? palette.accentStrongColor : palette.accentColor))
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
    }
}

extension ButtonStyle where Self == BKProminentButtonStyle {
    static var bkProminent: BKProminentButtonStyle { BKProminentButtonStyle() }
}

// MARK: - Theme button (header)

/// Short click / Enter / Space: next theme. 500ms press, right click, ↓, Shift+F10 or the menu key: native list of all
/// four. AppKit-backed so press timing, click suppression and keyboard focus behave like a native control.
struct ThemeButton: NSViewRepresentable {
    @ObservedObject var store: AppearanceStore

    func makeNSView(context: Context) -> ThemeButtonView {
        let v = ThemeButtonView()
        update(v)
        return v
    }

    func updateNSView(_ nsView: ThemeButtonView, context: Context) {
        update(nsView)
    }

    private func update(_ v: ThemeButtonView) {
        let s = store   // lives for the whole app (App @StateObject)
        v.palette = s.palette
        v.choice = s.choice
        v.statusText = s.accountStatusText
        v.onSelect = { s.select($0) }
        v.needsDisplay = true
    }
}

final class ThemeButtonView: NSView {
    var choice: ThemeChoice = .auto { didSet { if oldValue != choice { refreshAccessibility() } } }
    var palette: Palette = .light { didSet { if oldValue != palette { refreshAccessibility() } } }
    var statusText: String?
    var onSelect: (ThemeChoice) -> Void = { _ in }

    private static let side: CGFloat = 26
    private static let glyph: CGFloat = 20
    private var pressTimer: Timer?
    private var pressStart: NSPoint?
    private var pressActive = false
    private var suppressClick = false
    private var hovering = false
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        refreshAccessibility()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }
    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var accessibilityText: String {
        return "병기스타일 테마: \(choice.label) (누르면 \(choice.next.label), 길게 누르면 목록)"
    }

    private func refreshAccessibility() {
        toolTip = accessibilityText
        NSAccessibility.post(element: self, notification: .titleChanged)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { accessibilityText }
    override func accessibilityValue() -> Any? { choice.label }
    override func accessibilityPerformPress() -> Bool { cycle(); return true }
    override func accessibilityPerformShowMenu() -> Bool { showMenu(fromKeyboard: true); return true }

    // MARK: Drawing

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
    }
    override var focusRingMaskBounds: NSRect { bounds }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        cancelPress()
        needsDisplay = true
        return super.resignFirstResponder()
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        let fill = (pressActive || hovering) ? palette.surface2 : palette.surface
        Palette.nsColor(fill).setFill()
        box.fill()
        Palette.nsColor(palette.border2).setStroke()
        box.lineWidth = 1
        box.stroke()

        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        let inset = (bounds.width - Self.glyph) / 2
        ctx.translateBy(x: inset, y: (bounds.height - Self.glyph) / 2)
        ctx.scaleBy(x: Self.glyph / 24, y: Self.glyph / 24)
        ThemeGlyph.draw(choice, in: ctx, color: Palette.nsColor(palette.accent).cgColor)
        ctx.restoreGState()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                               owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) {
        hovering = false
        cancelPress()
        needsDisplay = true
    }

    // MARK: Pointer

    override func mouseDown(with event: NSEvent) {
        suppressClick = false   // a click swallowed by an earlier menu never carries over to a new press
        pressActive = true
        pressStart = convert(event.locationInWindow, from: nil)
        needsDisplay = true
        pressTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.longPressFired() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pressTimer = timer
    }

    private func longPressFired() {
        guard pressActive else { return }
        pressActive = false
        pressTimer = nil
        suppressClick = true   // the click that follows the long press must not also cycle
        needsDisplay = true
        showMenu(fromKeyboard: false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard pressActive, let start = pressStart else { return }
        let p = convert(event.locationInWindow, from: nil)
        if hypot(p.x - start.x, p.y - start.y) > 10 || !bounds.contains(p) { cancelPress() }
    }

    override func mouseUp(with event: NSEvent) {
        pressTimer?.invalidate()
        pressTimer = nil
        if suppressClick {
            suppressClick = false
            return
        }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasActive = pressActive
        pressActive = false
        needsDisplay = true
        if wasActive && inside { cycle() }
    }

    override func rightMouseDown(with event: NSEvent) {
        cancelPress()
        showMenu(fromKeyboard: false)
    }

    private func cancelPress() {
        pressTimer?.invalidate()
        pressTimer = nil
        if pressActive {
            pressActive = false
            needsDisplay = true
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76, 49:   // Return, keypad Enter, Space
            cycle()
        case 125:          // ↓
            showMenu(fromKeyboard: true)
        case 109 where event.modifierFlags.contains(.shift):   // Shift+F10
            showMenu(fromKeyboard: true)
        case 110:          // menu (contextual) key
            showMenu(fromKeyboard: true)
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: Actions

    private func cycle() {
        onSelect(choice.next)
    }

    private func showMenu(fromKeyboard: Bool) {
        let menu = NSMenu(title: "병기스타일 테마")
        menu.autoenablesItems = false
        for c in ThemeChoice.allCases {
            let item = NSMenuItem(title: c.label, action: #selector(pick(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = c.rawValue
            item.state = c == choice ? .on : .off   // native checkmark = checked menu item for VoiceOver
            menu.addItem(item)
        }
        if let statusText {
            menu.addItem(.separator())
            let note = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
        }
        // Opens below the button; arrows / Return / Esc are the native menu keys.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.height + 4), in: self)
        if fromKeyboard || window?.firstResponder === self {
            window?.makeFirstResponder(self)   // Esc / selection returns focus to the button
        }
    }

    @objc private func pick(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let c = ThemeChoice(rawValue: raw) else { return }
        onSelect(c)
    }
}

/// The reference 24×24 glyphs (stroke 1.7, round caps/joins, colour = accent), drawn in a y-down 24-unit space.
enum ThemeGlyph {
    static func draw(_ choice: ThemeChoice, in ctx: CGContext, color: CGColor) {
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(1.7)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let c = CGPoint(x: 12, y: 12)

        func circle(_ r: CGFloat) -> CGRect { CGRect(x: 12 - r, y: 12 - r, width: 2 * r, height: 2 * r) }
        func lines(_ segs: [(CGFloat, CGFloat, CGFloat, CGFloat)], width: CGFloat = 1.7) {
            ctx.setLineWidth(width)
            for s in segs {
                ctx.move(to: CGPoint(x: s.0, y: s.1))
                ctx.addLine(to: CGPoint(x: s.2, y: s.3))
            }
            ctx.strokePath()
            ctx.setLineWidth(1.7)
        }
        func polygon(_ pts: [(CGFloat, CGFloat)]) {
            ctx.move(to: CGPoint(x: pts[0].0, y: pts[0].1))
            for p in pts.dropFirst() { ctx.addLine(to: CGPoint(x: p.0, y: p.1)) }
            ctx.closePath()
        }

        switch choice {
        case .auto:
            // <circle r=8/><path d="M12 4a8 8 0 0 0 0 16z" fill/> — left half filled.
            ctx.strokeEllipse(in: circle(8))
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: 0, width: 12, height: 24))
            ctx.fillEllipse(in: circle(8))
            ctx.restoreGState()
        case .light:
            ctx.strokeEllipse(in: circle(3.8))
            lines([(12, 3.5, 12, 5.7), (12, 18.3, 12, 20.5), (3.5, 12, 5.7, 12), (18.3, 12, 20.5, 12),
                   (6, 6, 7.6, 7.6), (16.4, 16.4, 18, 18), (6, 18, 7.6, 16.4), (16.4, 7.6, 18, 6)])
        case .night:
            // r=9, dasharray 15.4 3.45, rotate(-80): three arcs starting at -80°, clockwise on screen.
            ctx.saveGState()
            let start = -80 * CGFloat.pi / 180
            ctx.addArc(center: c, radius: 9, startAngle: start, endAngle: start + 2 * .pi, clockwise: false)
            ctx.setLineDash(phase: 0, lengths: [15.4, 3.45])
            ctx.strokePath()
            ctx.restoreGState()
            ctx.setLineWidth(1.4)
            ctx.strokeEllipse(in: circle(5))
            ctx.fillEllipse(in: circle(1.7))
        case .ultron:
            // M6 4v9a6 6 0 0 0 12 0V4
            ctx.move(to: CGPoint(x: 6, y: 4))
            ctx.addLine(to: CGPoint(x: 6, y: 13))
            ctx.addArc(center: CGPoint(x: 12, y: 13), radius: 6, startAngle: .pi, endAngle: 0, clockwise: true)
            ctx.addLine(to: CGPoint(x: 18, y: 4))
            ctx.strokePath()
        }
    }
}
