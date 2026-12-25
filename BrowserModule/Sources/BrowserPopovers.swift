import SwiftUI
import AppKit
import WebKit

// ☰ 메뉴 팝오버와 영상 받기 팝오버가 함께 쓰는 색·타일·버튼.

enum BrowserBlue {
    static let fill = Color(red: 0.40, green: 0.81, blue: 1.0)
    static let onFill = Color(red: 0.03, green: 0.08, blue: 0.15)
    static func ink(_ palette: Palette) -> Color {
        palette.isDark ? fill : Color(red: 0.03, green: 0.43, blue: 0.72)
    }
}

/// 우클릭(또는 Control-클릭)만 받고 나머지 클릭은 아래 버튼으로 통과시킨다.
private struct RightClickCatcher: NSViewRepresentable {
    let action: () -> Void

    final class CatcherView: NSView {
        var action: (() -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown
                    || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }
        override func rightMouseDown(with event: NSEvent) { action?() }
        override func mouseDown(with event: NSEvent) { action?() }
    }

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.action = action
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) { view.action = action }
}

/// ☰ 메뉴의 아이콘 타일 하나. `isPinned`가 nil이면 주소줄에 고정할 수 없는 항목이다.
struct BrowserMenuTile: View {
    let title: String
    let symbol: String
    var subtitle: String? = nil
    var iconColor: Color? = nil
    var isOn = false
    var isPinned: Bool? = nil
    var isEnabled = true
    var onTogglePin: (() -> Void)? = nil
    let action: () -> Void

    @Environment(\.bkPalette) private var palette
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 25, weight: .regular))
                    .foregroundColor(iconColor ?? (isOn ? BrowserBlue.ink(palette) : palette.textColor))
                    .frame(height: 30)
                VStack(spacing: 1) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(palette.textColor)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 10))
                            .foregroundColor(palette.mutedColor)
                    }
                }
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 3)
            .frame(width: 100, height: 88)
            .background(RoundedRectangle(cornerRadius: 9)
                .fill(isOn ? BrowserBlue.fill.opacity(palette.isDark ? 0.16 : 0.20)
                      : (isHovering && isEnabled ? palette.surface2Color : palette.surfaceColor)))
            .overlay(RoundedRectangle(cornerRadius: 9)
                .strokeBorder(isOn ? BrowserBlue.ink(palette).opacity(0.55) : palette.borderColor, lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 3) {
                    if isPinned == true {
                        Image(systemName: "pin")
                            .font(.system(size: 10))
                            .foregroundColor(palette.text2Color)
                    }
                    if isOn {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(BrowserBlue.ink(palette))
                    }
                }
                .padding(6)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { isHovering = $0 }
        .overlay {
            if let onTogglePin { RightClickCatcher(action: onTogglePin) }
        }
        .accessibilityLabel([title, subtitle].compactMap { $0 }.joined(separator: ", "))
        .accessibilityValue([isOn ? "켜짐" : nil, isPinned == true ? "주소줄에 고정됨" : nil]
            .compactMap { $0 }.joined(separator: ", "))
        .modifier(PinAccessibilityAction(isPinned: isPinned, toggle: onTogglePin))
    }
}

private struct PinAccessibilityAction: ViewModifier {
    let isPinned: Bool?
    let toggle: (() -> Void)?

    func body(content: Content) -> some View {
        if let toggle {
            content.accessibilityAction(named: isPinned == true ? "주소줄 고정 해제" : "주소줄에 고정", toggle)
        } else {
            content
        }
    }
}

/// ☰ 메뉴의 하위 화면에서 쓰는 한 줄 항목.
struct BrowserMenuRowStyle: ButtonStyle {
    @Environment(\.bkPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13))
            .foregroundColor(configuration.role == .destructive ? palette.dangerColor : palette.textColor)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(configuration.isPressed ? palette.surface2Color : Color.clear))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}

/// 영상 미리보기. 보고 있는 탭과 같은 저장소(쿠키·연결 설정)를 쓰므로 페이지와 다른 연결로 나가지 않는다.
struct VideoPreviewView: NSViewRepresentable {
    let media: URL
    let page: URL
    let dataStore: WKWebsiteDataStore
    let userAgent: String?

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.customUserAgent = userAgent
        view.loadHTMLString(Self.html(media), baseURL: page)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: ()) {
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }

    private static func html(_ media: URL) -> String {
        let source = media.absoluteString
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return "<!doctype html><meta name=\"viewport\" content=\"width=device-width\">"
            + "<body style=\"margin:0;background:#000\">"
            + "<video src=\"\(source)\" controls autoplay playsinline style=\"width:100vw;height:100vh\"></video>"
    }
}
