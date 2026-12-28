import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 상단 탭 한 칸의 동작 선택: 기능(마우스 제스쳐와 같은 목록) · 실행 목록 · 직접 고른 앱/폴더.
public struct TrackpadEdgeActionPicker: View {
    @Binding private var action: TrackpadEdgeAction
    @ObservedObject private var preferences: BrowserPreferences
    @ObservedObject private var store: AddressSearchStore

    @MainActor
    public init(action: Binding<TrackpadEdgeAction>) {
        _action = action
        let preferences = HTDHostExport.shared.appModel.preferences
        self.preferences = preferences
        self.store = preferences.addressSearch
    }

    public var body: some View {
        Menu(title) {
            Button("지정 안 함") { action = TrackpadEdgeAction() }
            Menu("기능") {
                Button("화면 번역 캡처") { pick(.screenCapture, "", "화면 번역 캡처") }
                Button("Mission Control") { pick(.missionControl, "", "Mission Control") }
                Button("음소거 전환") { pick(.toggleMute, "", "음소거 전환") }
                Button("밝기 전환") { pick(.toggleBrightness, "", "밝기 전환") }
                Divider()
                ForEach(MouseGestureAction.allCases) { feature in
                    Button("한브라: \(feature.title)") { pick(.feature, feature.rawValue, feature.title) }
                }
            }
            Menu("마우스 제스쳐와 같은 동작") {
                ForEach(assignedShapes, id: \.shape.code) { item in
                    Button("\(item.shape.arrows) \(item.action.title)") {
                        pick(.gesture, item.shape.code, "\(item.shape.arrows) 제스쳐")
                    }
                }
            }
            Menu("실행 목록 · 앱") {
                if store.appShortcuts.isEmpty { Text("등록한 항목이 없습니다") }
                ForEach(store.appShortcuts) { shortcut in
                    Button("\(shortcut.alias) — \(shortcut.displayName)") { pick(.appShortcut, shortcut.id, shortcut.alias) }
                }
            }
            Menu("실행 목록 · 폴더") {
                if store.folderShortcuts.isEmpty { Text("등록한 항목이 없습니다") }
                ForEach(store.folderShortcuts) { folder in
                    Button("\(folder.alias) — \(folder.displayName)") { pick(.folderShortcut, folder.id, folder.alias) }
                }
            }
            Divider()
            Button("앱 선택…") { choose(folder: false) }
            Button("폴더 선택…") { choose(folder: true) }
        }
    }

    private var assignedShapes: [(shape: MouseGestureShape, action: MouseGestureAction)] {
        MouseGestureShape.all.compactMap { shape in
            let entry = preferences.mouseGestureBindings.first { $0.strokes == shape.code }
            let action = entry.map(\.effectiveAction) ?? shape.defaultAction
            return action.map { (shape, $0) }
        }
    }

    private var title: String {
        switch action.kind {
        case .none: return "지정 안 함"
        case .feature: return MouseGestureAction(rawValue: action.value)?.title ?? action.name
        case .gesture:
            let current = assignedShapes.first { $0.shape.code == action.value }?.action.title ?? "꺼짐"
            return "\(action.name): \(current)"
        case .appShortcut:
            return store.appShortcuts.first { $0.id == action.value }.map { "앱: \($0.alias)" } ?? "\(action.name) (지워짐)"
        case .folderShortcut:
            return store.folderShortcuts.first { $0.id == action.value }.map { "폴더: \($0.alias)" } ?? "\(action.name) (지워짐)"
        case .screenCapture, .missionControl, .toggleMute, .toggleBrightness, .app, .folder: return action.name
        }
    }

    private func pick(_ kind: TrackpadEdgeAction.Kind, _ value: String, _ name: String) {
        action = TrackpadEdgeAction(kind: kind, value: value, name: name)
    }

    private func choose(folder: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folder
        panel.canChooseDirectories = folder
        panel.allowsMultipleSelection = false
        if !folder {
            panel.allowedContentTypes = [.application]
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pick(folder ? .folder : .app, url.path, url.deletingPathExtension().lastPathComponent)
    }
}
