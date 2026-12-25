// ☰ 메뉴에서 관련된 두 동작을 한 줄에 나란히 놓는다(예: 앱으로 설치 | 설치한 앱).
// SwiftUI 메뉴는 한 줄 두 버튼을 보장하지 않아, 표식 항목을 만들고 메뉴가 열릴 때 전용 뷰로 바꾼다.
import AppKit

enum MenuPairRow {
    struct Action {
        let title: String
        let symbol: String
        let isEnabled: Bool
        let run: () -> Void
    }

    private static let sentinel: Character = "\u{2064}"
    private static var rows: [String: (Action, Action)] = [:]
    private static var titles: [String: String] = [:]

    /// 뷰로 바꾸지 못한 경우에도 읽을 수 있는 글자이며, 뒤의 보이지 않는 표식으로 줄과 탭을 구분한다.
    static func title(slot: String, tabID: UUID) -> String {
        titles["\(slot)|\(tabID)"] ?? slot
    }

    static func register(slot: String, tabID: UUID, left: Action, right: Action) {
        let marker = PageRefreshMenuMarker.markerTitle(for: tabID).drop { $0 != "\u{2063}" }
        let title = "\(left.title) | \(right.title)\(sentinel)\(slot)\(marker)"
        titles["\(slot)|\(tabID)"] = title
        rows[title] = (left, right)
    }

    @MainActor
    static func install(in menu: NSMenu) {
        for item in menu.items {
            if let row = rows[item.title] {
                item.view = MenuPairRowView(left: row.0, right: row.1)
            } else if let submenu = item.submenu {
                install(in: submenu)
            }
        }
    }
}

final class MenuPairRowView: NSView {
    private var halves: [(segment: PageRefreshMenuSegmentView, icon: NSImageView, label: NSTextField)] = []
    private let separator = NSBox()

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(left: MenuPairRow.Action, right: MenuPairRow.Action) {
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        autoresizingMask = [.width]
        for action in [left, right] {
            let segment = PageRefreshMenuSegmentView()
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
            let label = NSTextField(labelWithString: action.title)
            label.font = NSFont.menuFont(ofSize: 0)
            segment.isInteractive = action.isEnabled
            segment.setAccessibilityElement(true)
            segment.setAccessibilityRole(.button)
            segment.setAccessibilityLabel(action.title)
            segment.setAccessibilityEnabled(action.isEnabled)
            segment.toolTip = action.title
            segment.onPress = { [weak self] in
                self?.enclosingMenuItem?.menu?.cancelTracking()
                DispatchQueue.main.async { action.run() }
            }
            segment.onHoverChanged = { [weak self] in self?.updateColors() }
            segment.addSubview(icon)
            segment.addSubview(label)
            addSubview(segment)
            halves.append((segment, icon, label))
        }
        separator.boxType = .separator
        addSubview(separator)
        updateColors()
        layoutHalves()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        layoutHalves()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func layoutHalves() {
        let width = floor((bounds.width - 10) / 2)
        for (index, half) in halves.enumerated() {
            half.segment.frame = NSRect(x: 5 + CGFloat(index) * width, y: 2, width: width - 2, height: 22)
            half.icon.frame = NSRect(x: 9, y: 3, width: 16, height: 16)
            let height = ceil(half.label.intrinsicContentSize.height)
            half.label.frame = NSRect(x: 30, y: floor((22 - height) / 2), width: max(0, width - 36), height: height)
        }
        separator.frame = NSRect(x: 5 + width - 1, y: 6, width: 1, height: 14)
    }

    private func updateColors() {
        for half in halves {
            let color: NSColor = !half.segment.isInteractive ? .disabledControlTextColor
                : (half.segment.isHovered ? .selectedMenuItemTextColor : .labelColor)
            half.label.textColor = color
            half.icon.contentTintColor = color
        }
    }
}
