import Foundation
import AppKit
import WebKit

/// Browser mouse gestures implementation.
///
/// Behavior & Constraints:
/// - Right mouse button drag (right click down -> drag -> right click up).
/// - A trace is read as up/down/left/right strokes. One stroke needs `minDragDistance`; with two or more strokes
///   only the LAST TWO count (↑↓→ is ↓→), each at least `minStrokeLength`.
/// - Built-in actions: ← back, → forward, ↑ top, ↓ bottom, ←→ / →← reload, ↓← / ↓→ close tab.
/// - Normal context menu preserved when right click is not a deliberate drag.
/// - Tab safety: gestures only take effect on the active foreground tab.
/// - User toggle via BrowserPreferences / Settings.
/// - Each of the 16 one- and two-stroke shapes (`MouseGestureShape.all`) can be given an action or switched off
///   (`MouseGestureBinding`, one entry per shape). A shape without an entry runs its built-in action, or nothing.
public enum MouseGestureRecognizer {
    public static let minDragDistance: CGFloat = 40.0
    public static let dominanceRatio: CGFloat = 2.0

    /// The straight-line reading of a whole drag, used only when fewer than two strokes could be read.
    public static func recognize(start: CGPoint, end: CGPoint) -> MouseGestureStroke? {
        let dx = end.x - start.x
        let dy = end.y - start.y
        guard hypot(dx, dy) >= minDragDistance else { return nil }
        if abs(dx) >= abs(dy) * dominanceRatio { return dx < 0 ? .left : .right }
        // y grows downwards.
        if abs(dy) >= abs(dx) * dominanceRatio { return dy < 0 ? .up : .down }
        return nil
    }

    public static let minStrokeLength: CGFloat = 30.0
    public static let strokeTolerance: CGFloat = 12.0
    /// A slanted piece at least this long is a diagonal drag, not a rounded corner.
    public static let maxCornerChord: CGFloat = 45.0

    /// The trace as up/down/left/right strokes (y grows downwards). Slanted pieces are not strokes; `slanted` tells
    /// that a clear diagonal was among them.
    public static func strokes(points: [CGPoint]) -> (strokes: [MouseGestureStroke], slanted: Bool) {
        guard points.count >= 2 else { return ([], false) }
        // Split where x or y turns back first: simplification alone loses a stroke retraced inside the same line.
        let turns = Set(turningPoints(points.map(\.x)) + turningPoints(points.map(\.y)) + [0, points.count - 1]).sorted()
        var corners = [points[0]]
        for (from, to) in zip(turns, turns.dropFirst()) {
            corners += simplify(points[from...to], tolerance: strokeTolerance).dropFirst()
        }
        var result: [MouseGestureStroke] = []
        var slanted = false
        for (a, b) in zip(corners, corners.dropFirst()) {
            let dx = b.x - a.x
            let dy = b.y - a.y
            let length = hypot(dx, dy)
            guard length >= minStrokeLength else { continue }
            let stroke: MouseGestureStroke
            if abs(dx) >= abs(dy) * dominanceRatio {
                stroke = dx < 0 ? .left : .right
            } else if abs(dy) >= abs(dx) * dominanceRatio {
                stroke = dy < 0 ? .up : .down
            } else {
                if length >= maxCornerChord { slanted = true }
                continue
            }
            if result.last != stroke { result.append(stroke) }
        }
        return (result, slanted)
    }

    /// Indices of the extremes after which the value went back by more than `strokeTolerance`.
    private static func turningPoints(_ values: [CGFloat]) -> [Int] {
        var turns: [Int] = []
        var extreme = 0
        var direction: CGFloat = 0
        for i in values.indices.dropFirst() {
            let delta = values[i] - values[extreme]
            if direction == 0 {
                if abs(delta) > strokeTolerance {
                    direction = delta > 0 ? 1 : -1
                    extreme = i
                }
            } else if delta * direction >= 0 {
                extreme = i
            } else if abs(delta) > strokeTolerance {
                turns.append(extreme)
                direction = -direction
                extreme = i
            }
        }
        return turns
    }

    /// Ramer–Douglas–Peucker; distance is to the segment (not the line) so that a stroke retraced backwards is kept.
    private static func simplify(_ points: ArraySlice<CGPoint>, tolerance: CGFloat) -> [CGPoint] {
        guard let a = points.first, let b = points.last, points.count > 2 else { return Array(points) }
        let vx = b.x - a.x
        let vy = b.y - a.y
        let squared = vx * vx + vy * vy
        var farthest = points.startIndex
        var distance: CGFloat = 0
        for i in points.indices.dropFirst().dropLast() {
            let p = points[i]
            let t = squared > 0 ? min(1, max(0, ((p.x - a.x) * vx + (p.y - a.y) * vy) / squared)) : 0
            let d = hypot(p.x - a.x - t * vx, p.y - a.y - t * vy)
            if d > distance {
                distance = d
                farthest = i
            }
        }
        guard distance > tolerance else { return [a, b] }
        return simplify(points[points.startIndex...farthest], tolerance: tolerance).dropLast()
            + simplify(points[farthest..<points.endIndex], tolerance: tolerance)
    }

    /// The one lookup every surface uses. nil = nothing to run (the click is then treated like any unrecognised drag).
    ///
    /// 1. Two or more strokes: the last two alone decide. Their entry, else their built-in action, else nothing.
    ///    Earlier strokes and the straight-line reading are never used instead.
    /// 2. One stroke with no diagonal, dragged at least `minDragDistance`: that shape.
    /// 3. Otherwise the straight line from start to end decides, with the entry of the shape it names (including off).
    public static func action(points: [CGPoint], bindings: [MouseGestureBinding]) -> MouseGestureAction? {
        guard let start = points.first, let end = points.last else { return nil }
        let drawn = strokes(points: points)
        let shape: [MouseGestureStroke]
        // A single stroke keeps the longer minimum drag, so a short right click still opens the context menu.
        if drawn.strokes.count >= 2 {
            shape = Array(drawn.strokes.suffix(MouseGestureShape.maxStrokes))
        } else if !drawn.slanted, drawn.strokes.count == 1, hypot(end.x - start.x, end.y - start.y) >= minDragDistance {
            shape = drawn.strokes
        } else if let straight = recognize(start: start, end: end) {
            shape = [straight]
        } else {
            return nil
        }
        let code = MouseGestureStroke.code(shape)
        if let entry = bindings.first(where: { $0.strokes == code }) { return entry.effectiveAction }
        return MouseGestureShape(strokes: shape).defaultAction
    }
}

// MARK: - Strokes, actions and user bindings

public enum MouseGestureStroke: Character, CaseIterable {
    case up = "U", down = "D", left = "L", right = "R"

    var arrow: String {
        switch self {
        case .up: return "↑"
        case .down: return "↓"
        case .left: return "←"
        case .right: return "→"
        }
    }

    var spokenName: String {
        switch self {
        case .up: return "위"
        case .down: return "아래"
        case .left: return "왼쪽"
        case .right: return "오른쪽"
        }
    }

    var isHorizontal: Bool { self == .left || self == .right }

    static func code(_ strokes: [MouseGestureStroke]) -> String { String(strokes.map(\.rawValue)) }

    /// nil when the text holds anything but U, D, L, R.
    static func parse(_ code: String) -> [MouseGestureStroke]? {
        let strokes = code.compactMap { MouseGestureStroke(rawValue: $0) }
        return strokes.count == code.count ? strokes : nil
    }
}

public enum MouseGestureSurface: CaseIterable {
    /// `scrollArea`: any other scrolling place of the app (settings, tools, sheets, popup windows, other web views).
    case web, startPage, lounge, scrollArea

    var title: String {
        switch self {
        case .web: return "웹페이지"
        case .startPage: return "즐겨찾기·시작 화면"
        case .lounge: return "라운지"
        case .scrollArea: return "그 밖의 스크롤 화면"
        }
    }
}

/// The closed list of built-in browser actions a gesture can run. Nothing else can be bound.
public enum MouseGestureAction: String, CaseIterable, Codable, Identifiable {
    case back, forward, reload, scrollTop, scrollBottom
    case newTab, closeTab, previousTab, nextTab, tabOverview, favorites, lounge

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .back: return "뒤로 가기"
        case .forward: return "앞으로 가기"
        case .reload: return "새로고침"
        case .scrollTop: return "맨 위로"
        case .scrollBottom: return "맨 아래로"
        case .newTab: return "새 탭"
        case .closeTab: return "현재 탭 닫기"
        case .previousTab: return "이전 탭"
        case .nextTab: return "다음 탭"
        case .tabOverview: return "탭 모아 보기"
        case .favorites: return "즐겨찾기 화면 열기"
        case .lounge: return "라운지 열기·닫기"
        }
    }

    var explanation: String {
        switch self {
        case .back: return "이전에 보던 페이지로 돌아갑니다."
        case .forward: return "뒤로 가기 전의 페이지로 다시 갑니다."
        case .reload: return "지금 페이지를 다시 불러옵니다."
        case .scrollTop: return "가리킨 스크롤 영역의 맨 위로 이동합니다. 좌우로만 스크롤되는 곳은 맨 앞으로 갑니다."
        case .scrollBottom: return "가리킨 스크롤 영역의 맨 아래로 이동합니다. 좌우로만 스크롤되는 곳은 맨 끝으로 갑니다."
        case .newTab: return "새 탭을 엽니다. 비어 있는 새 탭이 있으면 그 탭을 보여 줍니다."
        case .closeTab: return "보고 있는 탭을 닫습니다."
        case .previousTab: return "탭 줄에서 앞(왼쪽) 탭으로 옮깁니다."
        case .nextTab: return "탭 줄에서 뒤(오른쪽) 탭으로 옮깁니다."
        case .tabOverview: return "열린 탭을 한 화면에 모아 보여 줍니다."
        case .favorites: return "즐겨찾기 화면을 엽니다."
        case .lounge: return "라운지를 열고, 라운지에서는 닫습니다."
        }
    }

    func isAvailable(on surface: MouseGestureSurface) -> Bool {
        switch self {
        case .back, .forward, .reload: return surface == .web
        case .closeTab: return surface == .web || surface == .startPage
        case .previousTab, .nextTab: return surface != .scrollArea
        case .scrollTop, .scrollBottom, .newTab, .tabOverview, .favorites, .lounge: return true
        }
    }

    var availabilityText: String {
        let surfaces = MouseGestureSurface.allCases.filter { isAvailable(on: $0) }
        if surfaces.count == MouseGestureSurface.allCases.count { return "스크롤되는 모든 화면과 브라우저 화면" }
        let text = surfaces.map(\.title).joined(separator: ", ")
        return self == .closeTab ? text + "(새 탭만, 고정 즐겨찾기 화면 제외)" : text
    }
}

/// The user's setting for one shape. Shapes without a setting keep their built-in behaviour.
public struct MouseGestureBinding: Codable, Equatable, Identifiable {
    public var id: UUID
    /// "U", "D", "L", "R" in drawing order.
    public var strokes: String
    /// nil = "지정 안 함": nothing runs, and the entry cannot be switched on.
    public var action: MouseGestureAction?
    public var enabled: Bool

    public init(id: UUID = UUID(), strokes: String, action: MouseGestureAction?, enabled: Bool = true) {
        self.id = id
        self.strokes = strokes
        self.action = action
        self.enabled = enabled
    }

    /// Entries written before the per-shape switch have no `enabled` key.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        strokes = try container.decode(String.self, forKey: .strokes)
        action = try container.decodeIfPresent(MouseGestureAction.self, forKey: .action)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    var effectiveAction: MouseGestureAction? { enabled ? action : nil }
}

/// One recognisable shape: 1 or 2 strokes with no direction twice in a row.
public struct MouseGestureShape: Identifiable, Equatable {
    public static let maxStrokes = 2

    public let strokes: [MouseGestureStroke]
    public var code: String { MouseGestureStroke.code(strokes) }
    public var id: String { code }
    var arrows: String { strokes.map(\.arrow).joined() }
    var spokenName: String { strokes.map(\.spokenName).joined(separator: ", ") }

    var isShake: Bool { strokes.count >= 2 && strokes.allSatisfy(\.isHorizontal) }

    /// What the shape does while the user has not set it.
    var defaultAction: MouseGestureAction? {
        if isShake { return .reload }
        switch code {
        case "L": return .back
        case "R": return .forward
        case "U": return .scrollTop
        case "D": return .scrollBottom
        case "DL", "DR": return .closeTab
        default: return nil
        }
    }

    /// All 4 + 12 = 16 shapes, shortest first.
    public static let all: [MouseGestureShape] = {
        var level: [[MouseGestureStroke]] = [[]]
        var result: [MouseGestureShape] = []
        for _ in 1...maxStrokes {
            level = level.flatMap { prefix in
                MouseGestureStroke.allCases.filter { $0 != prefix.last }.map { prefix + [$0] }
            }
            result += level.map { MouseGestureShape(strokes: $0) }
        }
        return result
    }()
}

public enum MouseGestureRules {
    /// nil when `code` is a recognisable shape.
    public static func problem(strokes code: String) -> String? {
        guard let strokes = MouseGestureStroke.parse(code) else { return "방향은 위·아래·왼쪽·오른쪽만 쓸 수 있습니다." }
        if strokes.isEmpty || strokes.count > MouseGestureShape.maxStrokes {
            return "방향은 1번에서 \(MouseGestureShape.maxStrokes)번까지입니다."
        }
        if zip(strokes, strokes.dropFirst()).contains(where: { $0 == $1 }) {
            return "같은 방향을 이어서 넣을 수 없습니다. 한 번 끈 것과 구별되지 않습니다."
        }
        return nil
    }

    /// The stored form of one entry: never on without an action. nil when it says nothing beyond the shape's
    /// untouched state (built-in action on, or no action) or the shape is unknown.
    static func normalized(_ binding: MouseGestureBinding) -> MouseGestureBinding? {
        guard problem(strokes: binding.strokes) == nil,
              let strokes = MouseGestureStroke.parse(binding.strokes) else { return nil }
        var result = binding
        result.enabled = binding.enabled && binding.action != nil
        let builtIn = MouseGestureShape(strokes: strokes).defaultAction
        return result.action == builtIn && result.enabled == (builtIn != nil) ? nil : result
    }

    /// Readable entries only, one per shape (the first wins), in stored form.
    static func sanitized(_ bindings: [MouseGestureBinding]) -> [MouseGestureBinding] {
        var seen = Set<String>()
        return bindings
            .filter { problem(strokes: $0.strokes) == nil && seen.insert($0.strokes).inserted }
            .compactMap(normalized)
    }
}

// MARK: - Action dispatch

@MainActor
enum MouseGestureDispatcher {
    /// Runs one recognised gesture. The caller has already checked that its surface is the visible, active one.
    /// `model` is the browser model on screen; an action the surface cannot run is explained in its banner.
    static func perform(_ action: MouseGestureAction, on surface: MouseGestureSurface, app: AppModel,
                        model: LoginBrowserModel, scrollTop: () -> Void, scrollBottom: () -> Void) {
        let name = "마우스 제스쳐 '\(action.title)'"
        guard action.isAvailable(on: surface) else {
            model.notice = "\(name): \(surface.title)에서는 지원하지 않습니다."
            return
        }
        switch action {
        case .back: model.goBack()
        case .forward: model.goForward()
        case .reload: model.reload()
        case .scrollTop: scrollTop()
        case .scrollBottom: scrollBottom()
        case .newTab: app.openExplicitBlankTab()
        case .closeTab:
            if app.favoritesHome === model {
                model.notice = "\(name): 고정 즐겨찾기 화면은 닫는 탭이 아닙니다."
            } else {
                app.closeTab(model.tabID)
            }
        case .previousTab, .nextTab:
            let tabs = app.pageTabs
            guard let index = tabs.firstIndex(where: { $0.tabID == app.selectedTabID }),
                  tabs.count > 1 || surface != .web else {
                model.notice = "\(name): 옮겨 갈 다른 탭이 없습니다."
                return
            }
            let step = action == .nextTab ? 1 : tabs.count - 1
            app.selectTab(tabs[(index + step) % tabs.count].tabID)
        case .tabOverview: app.setTabOverviewPresented(true)
        case .favorites: app.selectFavoritesHome()
        case .lounge:
            guard app.lounge != nil else {
                model.notice = "\(name): 이 앱에는 라운지가 없습니다."
                return
            }
            app.toggleLounge()
        }
    }
}
