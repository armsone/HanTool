import AppKit
import SwiftUI

/// 트랙패드 상단 탭이 실행하는 동작. 마우스 제스쳐 동작 목록·주소창 실행 목록을 그대로 참조한다(따로 복사하지 않는다).
public struct TrackpadEdgeAction: Codable, Hashable {
    public enum Kind: String, Codable {
        case none, feature, gesture, screenCapture, missionControl, appShortcut, folderShortcut, app, folder, toggleMute, toggleBrightness
    }

    public var kind: Kind
    /// feature: MouseGestureAction, gesture: U/D/L/R 모양, *Shortcut: 실행 목록 id, app·folder: 경로
    public var value: String
    /// 실행 목록에서 지워진 항목도 알아볼 수 있게 고를 때의 이름을 남긴다.
    public var name: String

    public init(kind: Kind = .none, value: String = "", name: String = "") {
        self.kind = kind
        self.value = value
        self.name = name
    }
}

/// 입력 단계가 있는 실행 목록 앱은 주소줄과 같은 실행 경로(BrowserView)를 써야 한다. 한 번만 가져간다.
@MainActor
enum TrackpadEdgeShortcutRequest {
    static let posted = Notification.Name("HanToolTrackpadEdgeShortcut")
    private static var pending: (shortcut: AppShortcut, expires: Date)?

    static func send(_ shortcut: AppShortcut) {
        pending = (shortcut, Date().addingTimeInterval(3))
        // 방금 앞으로 가져온 화면이 갱신된 뒤에 알린다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationCenter.default.post(name: posted, object: nil)
        }
    }

    static func take() -> AppShortcut? {
        guard let value = pending else { return nil }
        pending = nil
        return value.expires > Date() ? value.shortcut : nil
    }
}

struct TrackpadEdgeShortcutRunner: ViewModifier {
    let isActive: Bool
    let run: (AppShortcut) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { consume() }
            .onReceive(NotificationCenter.default.publisher(for: TrackpadEdgeShortcutRequest.posted)) { _ in consume() }
    }

    private func consume() {
        guard isActive, let shortcut = TrackpadEdgeShortcutRequest.take() else { return }
        run(shortcut)
    }
}

public extension HTDHostExport {
    /// 탭 한 번에 한 번 실행한다. 실패하면 사용자에게 보일 이유를 돌려준다.
    /// `openMainWindow`는 한브라 화면이 필요한 동작에서만 부른다.
    func performTrackpadEdgeAction(_ action: TrackpadEdgeAction, openMainWindow: @escaping () -> Void) -> String? {
        let preferences = appModel.preferences
        switch action.kind {
        case .none:
            return "동작이 지정되지 않은 탭입니다."
        case .feature:
            guard let feature = MouseGestureAction(rawValue: action.value) else { return "알 수 없는 기능입니다." }
            runTrackpadEdgeFeature(feature, openMainWindow: openMainWindow)
        case .gesture:
            // 마우스 제스쳐 설정에서 그 모양에 지금 지정된 동작(끈 모양은 실행하지 않는다).
            guard let strokes = MouseGestureStroke.parse(action.value) else { return "알 수 없는 제스쳐 모양입니다." }
            let entry = preferences.mouseGestureBindings.first { $0.strokes == action.value }
            let feature = entry.map(\.effectiveAction) ?? MouseGestureShape(strokes: strokes).defaultAction
            guard let feature else { return "이 마우스 제스쳐는 꺼져 있거나 동작이 없습니다." }
            runTrackpadEdgeFeature(feature, openMainWindow: openMainWindow)
        case .toggleMute:
            // 오디오 장치 제어는 호스트(TrackpadAudioControl)가 맡아 여기까지 오지 않는다.
            return "음소거 전환은 트랙패드 상단 탭에서만 실행할 수 있습니다."
        case .toggleBrightness:
            // 화면 밝기 제어도 호스트(TrackpadBrightnessPresets)가 맡는다.
            return "밝기 전환은 트랙패드 상단 탭에서만 실행할 수 있습니다."
        case .screenCapture:
            startScreenCapture()
        case .missionControl:
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
        case .appShortcut:
            guard let shortcut = preferences.addressSearch.appShortcuts.first(where: { $0.id == action.value }) else {
                return "실행 목록에서 지워진 앱입니다: \(action.name)"
            }
            if shortcut.steps.isEmpty, shortcut.bundleIdentifier != "com.apple.Terminal" {
                var url = URL(fileURLWithPath: shortcut.appPath)
                if !FileManager.default.fileExists(atPath: url.path),
                   let moved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: shortcut.bundleIdentifier) {
                    url = moved
                }
                return openTrackpadEdgeApp(url)
            }
            openMainWindow()
            TrackpadEdgeShortcutRequest.send(shortcut)
        case .folderShortcut:
            guard let folder = preferences.addressSearch.folderShortcuts.first(where: { $0.id == action.value }) else {
                return "실행 목록에서 지워진 폴더입니다: \(action.name)"
            }
            return openTrackpadEdgeFolder(folder.folderPath)
        case .app:
            return openTrackpadEdgeApp(URL(fileURLWithPath: action.value))
        case .folder:
            return openTrackpadEdgeFolder(action.value)
        }
        return nil
    }

    private func openTrackpadEdgeApp(_ url: URL) -> String? {
        guard url.pathExtension == "app", FileManager.default.fileExists(atPath: url.path) else {
            return "앱을 찾을 수 없습니다: \(url.lastPathComponent)"
        }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        return nil
    }

    private func openTrackpadEdgeFolder(_ path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
              (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) != true else {
            return "폴더를 찾을 수 없습니다: \(path)"
        }
        NSWorkspace.shared.open(url)
        return nil
    }

    private func runTrackpadEdgeFeature(_ feature: MouseGestureAction, openMainWindow: () -> Void) {
        openMainWindow()
        let app = appModel
        let model = app.browser
        let surface: MouseGestureSurface = model.currentURL != nil && !model.isShowingHome ? .web : .startPage
        let scroll = { (script: String) in
            model.webView?.evaluateJavaScript(script, completionHandler: nil)
            return ()
        }
        MouseGestureDispatcher.perform(feature, on: surface, app: app, model: model,
                                       scrollTop: { scroll("window.scrollTo(0, 0)") },
                                       scrollBottom: { scroll("window.scrollTo(0, document.scrollingElement.scrollHeight)") })
    }
}
