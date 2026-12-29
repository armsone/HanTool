import AppKit
import SwiftUI
import HTTHTDCore

/// 한브라·비서 두 번 누르기 선택. 브라우저 설정과 '제스쳐 › 단축키'가 같은 설정을 보여 준다.
struct DoubleTapShortcutRows: View {
    @ObservedObject private var shortcut = BrowserDoubleTapShortcut.shared

    var body: some View {
        row("한브라 호출", selection: $shortcut.browserModifier)
        row("비서 호출", selection: $shortcut.assistantModifier)
        windowTargetRow
        if let appDelegate = NSApp.delegate as? AppDelegate {
            AppearanceShortcutPickerRow(appDelegate: appDelegate)
        }

        if (shortcut.browserModifier != .off || shortcut.assistantModifier != .off) && !shortcut.isAccessibilityTrusted {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.httWarn)
                    Text("다른 앱 실행 중 전역 키 감지에는 손쉬운 사용 권한이 필요합니다. 권한이 없으면 한툴 앱 외부에서의 두 번 누름이 동작하지 않을 수 있습니다.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button("손쉬운 사용 권한 설정 열기…") {
                    InputMateCoordinator.shared.appState.requestAccessibilityAndRetry()
                    shortcut.updateAccessibilityStatus()
                }
                .controlSize(.small)
            }
            .padding(.vertical, 2)
        }
    }

    /// 브라우저 창이 여러 개일 때 두 번 누르기로 부를 창. 열린 창(닫힌 창 제외)의 연 순서만 보며 포커스와 무관하다.
    private var windowTargetRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("한브라·비서 창이 여러 개일 때")
                Spacer()
                Picker("한브라·비서 창이 여러 개일 때", selection: $shortcut.windowTarget) {
                    ForEach(BrowserDoubleTapWindowTarget.allCases) { target in
                        Text(target.displayName).tag(target)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 170)
            }
            Text("한브라 두 번 누르기와 비서 두 번 누르기가 부를 창입니다. 열려 있는 창 중 연 순서로 고르며, 어느 창에 포커스가 있든 같습니다. 비서는 고른 창에 대화 그대로 붙어 나타나고, 열린 창이 없으면 새로 엽니다.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func row(_ title: String, selection: Binding<BrowserDoubleTapModifier>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker(title, selection: selection) {
                ForEach(BrowserDoubleTapModifier.allCases) { modifier in
                    Text(modifier.displayName).tag(modifier)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 170)
        }
    }
}

private struct AppearanceShortcutPickerRow: View {
    @ObservedObject var appDelegate: AppDelegate

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("macOS 라이트/다크 모드 전환")
                Spacer()
                Picker(
                    "macOS 라이트/다크 모드 전환",
                    selection: Binding(
                        get: { appDelegate.appearanceIncludeShift },
                        set: { appDelegate.setAppearanceIncludeShift($0) }
                    )
                ) {
                    Text("⇧⌃⌥⌘D").tag(true)
                    Text("⌃⌥⌘D").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 170)
            }

            if let error = appDelegate.appearanceShortcutError, !error.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.httWarn)
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct GlobalShortcutsSectionContent: View {
    @ObservedObject var appDelegate: AppDelegate
    let isAccessibilityTrusted: Bool
    let trackpadProtectionEnabled: Bool
    let line: (String, String) -> AnyView
    let onOff: (Bool) -> String
    let openClipboard: () -> Void
    let openTrackpad: () -> Void

    var body: some View {
        ForEach(appDelegate.globalShortcuts, id: \.keys) { item in
            line(item.keys, "\(item.title)\n상태: \(item.status)")
        }
        line("⇧ 누른 채 ⌘⌘", "클립보드 팝업 열기" + (isAccessibilityTrusted ? "" : "\n손쉬운 사용 권한이 없어 다른 앱에서는 동작이 제한될 수 있습니다."))
        line("⌃⌥⌘ Esc", "트랙패드 잠금 긴급 해제 (입력 도우미)\n트랙패드 잠금 보호: \(onOff(trackpadProtectionEnabled))")
        HStack {
            Button("클립보드 화면 열기", action: openClipboard)
            Button("트랙패드 설정…", action: openTrackpad)
        }
    }
}

/// '제스쳐 › 단축키'의 한툴 공통 부분. 창·시스템 단축키는 여기서 켜고 끄거나 추가하며, 나머지는 이미 있는 값과 설정을 보여 준다.
struct HostShortcutsView: View {
    @ObservedObject private var clipboard = ClipboardHistoryShortcut.shared
    @ObservedObject private var input = InputMateCoordinator.shared.settings

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            box("호출·단축키 (바꿀 수 있음)") {
                DoubleTapShortcutRows()
            }

            box("전역 단축키 · 다른 앱에서도 동작") {
                if let appDelegate = NSApp.delegate as? AppDelegate {
                    GlobalShortcutsSectionContent(
                        appDelegate: appDelegate,
                        isAccessibilityTrusted: clipboard.isAccessibilityTrusted,
                        trackpadProtectionEnabled: input.preferences.trackpadProtectionEnabled,
                        line: { keys, what in AnyView(line(keys, what)) },
                        onOff: onOff,
                        openClipboard: {
                            UnifiedNavigationModel.shared.selectDestination(
                                .clipboardHistory,
                                appModel: HTDHostExport.shared.appModel,
                                selectTool: HTDHostExport.shared.selectToolFromSidebar,
                                clearTool: HTDHostExport.shared.clearHostedTool)
                        },
                        openTrackpad: { openInput("input.trackpad") }
                    )
                } else {
                    line("⇧ 누른 채 ⌘⌘", "클립보드 팝업 열기" + (clipboard.isAccessibilityTrusted ? "" : "\n손쉬운 사용 권한이 없어 다른 앱에서는 동작이 제한될 수 있습니다."))
                    line("⌃⌥⌘ Esc", "트랙패드 잠금 긴급 해제 (입력 도우미)\n트랙패드 잠금 보호: \(onOff(input.preferences.trackpadProtectionEnabled))")
                    HStack {
                        Button("클립보드 화면 열기") {
                            UnifiedNavigationModel.shared.selectDestination(
                                .clipboardHistory,
                                appModel: HTDHostExport.shared.appModel,
                                selectTool: HTDHostExport.shared.selectToolFromSidebar,
                                clearTool: HTDHostExport.shared.clearHostedTool)
                        }
                        Button("트랙패드 설정…") { openInput("input.trackpad") }
                    }
                }
            }

            box("창·시스템·주소창 명령 단축키 · 다른 앱에서도 동작 (켜고 끄거나 추가 가능)") {
                WindowShortcutsSection()
            }

            box("입력 도우미 입력 명령 (켜고 끌 수 있음)") {
                line("'' (따옴표 두 번)", "앞 단어 변환·한영 번역 — \(onOff(input.preferences.manualWordConversionEnabled))")
                line("\\\\ (역슬래시 두 번)", "줄 전체 문장 번역 — \(onOff(input.preferences.sentenceTranslationEnabled))")
                line("변환 직후 Delete", "되돌리기")
                Button("한글 교정 설정에서 바꾸기…") { openInput("input.koreanTypo") }
            }

            box("메뉴 단축키 · 한툴이 앞에 있을 때 (바꿀 수 없음)") {
                ForEach(Self.menuShortcuts(), id: \.id) { item in
                    line(item.keys, item.title)
                }
            }

            box("클립보드 팝업·화면 번역 캡처 창 안 (바꿀 수 없음)") {
                line("⌘1 ~ ⌘9", "클립보드 팝업: 해당 순번 항목 선택")
                line("↑ ↓ · Return · Esc", "클립보드 팝업: 이동 · 선택 · 닫기 (↑↓로 이동한 뒤에는 Space도 선택)")
                line("Space", "캡처 창: 번역과 원본 전환")
                line("Return", "캡처 창: 새 캡처 · 번역과 원본 전환")
                line("Esc", "캡처 창 닫기")
            }
        }
    }

    private func openInput(_ child: String) {
        UnifiedNavigationModel.shared.selectInputChild(child, selectTool: HTDHostExport.shared.selectToolFromSidebar)
    }

    private func onOff(_ value: Bool) -> String { value ? "켜짐" : "꺼짐" }

    private func box(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 6) { content() }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func line(_ keys: String, _ what: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(keys).font(.body.weight(.semibold)).frame(width: 150, alignment: .leading)
            Text(what)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: 지금 메뉴 막대에 있는 값

    struct MenuShortcut {
        let id: Int
        let keys: String
        let title: String
    }

    /// 목록에서만 빼는 표시 키(메뉴와 기능은 그대로).
    private static let hiddenMenuKeys: Set<String> = [
        "fn E", "fn ⌃F", "fn ⌃C", "fn F", "fn ⌃R", "⌘0", "⇧⌘B", "⇧⌘J", "⇧⌘P"
    ]

    static func menuShortcuts(in menu: NSMenu? = NSApp.mainMenu) -> [MenuShortcut] {
        var result: [MenuShortcut] = []
        func walk(_ menu: NSMenu, path: String) {
            for item in menu.items where !item.isHidden {
                if let submenu = item.submenu {
                    if submenu !== NSApp.servicesMenu {
                        walk(submenu, path: submenu.title.isEmpty ? "한툴" : submenu.title)
                    }
                } else if !item.keyEquivalent.isEmpty {
                    let keys = keyText(item.keyEquivalent, item.keyEquivalentModifierMask)
                    guard !hiddenMenuKeys.contains(keys) else { continue }
                    result.append(MenuShortcut(id: result.count, keys: keys, title: "\(path) › \(item.title)"))
                }
            }
        }
        if let menu { walk(menu, path: "한툴") }
        return result
    }

    static func keyText(_ key: String, _ mask: NSEvent.ModifierFlags) -> String {
        var text = ""
        if mask.contains(.function) { text += "fn " }
        if mask.contains(.control) { text += "⌃" }
        if mask.contains(.option) { text += "⌥" }
        // 대문자 keyEquivalent는 Shift를 함께 뜻한다.
        if mask.contains(.shift) || key != key.lowercased() { text += "⇧" }
        if mask.contains(.command) { text += "⌘" }
        switch key {
        case "\u{8}", "\u{7f}": return text + "⌫"
        case "\r": return text + "Return"
        case "\u{1b}": return text + "Esc"
        case "\t": return text + "Tab"
        case " ": return text + "Space"
        default: return text + key.uppercased()
        }
    }
}

/// '제스쳐 › 트랙패드'. 입력 도우미에서 옮겨 온 네 손가락 스와이프 설정(같은 GuardPreferences 값·저장·즉시 반영).
/// 전체 사용 스위치와 별개로 위·아래·왼쪽·오른쪽마다 동작을 고른다. 사용자 지정은 목록에서 고르는 방식이라 키 감시가 필요 없다.
struct HostTrackpadGestureView: View {
    @ObservedObject private var settings = InputMateCoordinator.shared.settings

    /// 사용자 지정 단축키에서 고를 수 있는 키(ANSI 가상 키 코드).
    static let customKeys: [(name: String, code: Int)] = {
        let letters: [(String, Int)] = [("A", 0), ("B", 11), ("C", 8), ("D", 2), ("E", 14), ("F", 3), ("G", 5), ("H", 4), ("I", 34),
                                        ("J", 38), ("K", 40), ("L", 37), ("M", 46), ("N", 45), ("O", 31), ("P", 35), ("Q", 12),
                                        ("R", 15), ("S", 1), ("T", 17), ("U", 32), ("V", 9), ("W", 13), ("X", 7), ("Y", 16), ("Z", 6)]
        let digits: [(String, Int)] = [("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23), ("6", 22), ("7", 26), ("8", 28), ("9", 25), ("0", 29)]
        let others: [(String, Int)] = [("[", 33), ("]", 30), ("-", 27), ("=", 24), (",", 43), (".", 47), ("/", 44), ("`", 50),
                                       ("Space", 49), ("Return", 36), ("Tab", 48), ("Esc", 53), ("←", 123), ("→", 124), ("↓", 125), ("↑", 126),
                                       ("F1", 122), ("F2", 120), ("F3", 99), ("F4", 118), ("F5", 96), ("F6", 97), ("F7", 98), ("F8", 100),
                                       ("F9", 101), ("F10", 109), ("F11", 103), ("F12", 111)]
        return (letters + digits + others).map { (name: $0.0, code: $0.1) }
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                TrackpadEdgeSettingsView()

                GroupBox("네 손가락 스와이프") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("네 손가락 스와이프 사용", isOn: $settings.preferences.fourFingerSwipeEnabled)
                        Text("기본: 위 Mission Control · 아래 ⌘W 닫기 · 왼쪽 ⌘[ 뒤로 · 오른쪽 ⌘] 앞으로. 네 방향 모두 동작을 바꿀 수 있습니다. 닫기는 아래 방향이면 활성 창에, 다른 방향이면 포인터 아래 창에 적용됩니다.")
                            .font(.caption)
                        directionRow("위", \.fourFingerSwipeUp)
                        directionRow("아래", \.fourFingerSwipeDown)
                        directionRow("왼쪽", \.fourFingerSwipeLeft)
                        directionRow("오른쪽", \.fourFingerSwipeRight)
                        ForEach(notices, id: \.self) { text in
                            Text(text).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }

            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private var notices: [String] {
        let prefs = settings.preferences
        var result = [
            "기본은 꺼져 있습니다(닫기를 지정한 방향은 창·탭을 닫습니다). 선택한 동작은 즉시 저장·반영됩니다. 키 동작은 손쉬운 사용 권한이 있을 때 실행됩니다. BetterTouchTool 등 다른 제스처 앱과도 중복될 수 있습니다. 시스템 설정은 바꾸지 않습니다.",
            "macOS의 같은 네 손가락 제스처(시스템 설정 > 트랙패드)와 중복되면 두 번 동작할 수 있으니 한쪽을 꺼 주세요."
        ]
        if prefs.fourFingerSwipeUp.kind == .missionControl {
            result.append("위 스와이프가 Mission Control일 때는 시스템이 이미 네 손가락 위를 Mission Control로 처리 중이면 시스템에 맡기고, 아니면 한툴이 직접 엽니다. 다른 방향의 Mission Control은 항상 한툴이 직접 엽니다.")
        } else if InputMateAppState.systemHandlesFourFingerUpSwipe() {
            result.append("지금 macOS가 네 손가락 위 쓸기를 Mission Control로 처리하고 있어, 위 방향에 다른 동작을 지정해도 시스템 Mission Control이 함께 열립니다. 시스템 설정에서 해당 제스처를 꺼 주세요.")
        }
        return result
    }

    private func directionRow(_ title: String, _ path: WritableKeyPath<GuardPreferences, FourFingerSwipeAction>) -> some View {
        let action = settings.preferences[keyPath: path]
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).frame(width: 60, alignment: .leading)
                Picker(title, selection: kindBinding(path)) {
                    Text("사용 안 함").tag(FourFingerSwipeAction.Kind.none)
                    Text("뒤로 ⌘[").tag(FourFingerSwipeAction.Kind.back)
                    Text("앞으로 ⌘]").tag(FourFingerSwipeAction.Kind.forward)
                    Text("닫기 ⌘W").tag(FourFingerSwipeAction.Kind.close)
                    Text("Mission Control").tag(FourFingerSwipeAction.Kind.missionControl)
                    Text("사용자 지정 단축키").tag(FourFingerSwipeAction.Kind.custom)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 190)
                Spacer()
            }
            if action.kind == .custom {
                HStack(spacing: 10) {
                    Spacer().frame(width: 60)
                    modifierToggle("⌃", FourFingerSwipeAction.controlBit, path)
                    modifierToggle("⌥", FourFingerSwipeAction.optionBit, path)
                    modifierToggle("⇧", FourFingerSwipeAction.shiftBit, path)
                    modifierToggle("⌘", FourFingerSwipeAction.commandBit, path)
                    Picker("키", selection: keyBinding(path)) {
                        ForEach(Self.customKeys, id: \.code) { Text($0.name).tag($0.code) }
                    }
                    .labelsHidden()
                    .frame(width: 100)
                    Spacer()
                }
                if !action.isRunnable {
                    Text("⌘ ⌥ ⌃ 중 하나 이상을 선택해야 실행됩니다.")
                        .font(.caption).foregroundStyle(.httWarn)
                        .padding(.leading, 70)
                }
            }
        }
    }

    private func modifierToggle(_ label: String, _ bit: Int, _ path: WritableKeyPath<GuardPreferences, FourFingerSwipeAction>) -> some View {
        Toggle(label, isOn: Binding(
            get: { settings.preferences[keyPath: path].modifiers & bit != 0 },
            set: { on in
                var value = settings.preferences[keyPath: path]
                value.modifiers = on ? value.modifiers | bit : value.modifiers & ~bit
                settings.preferences[keyPath: path] = value
            }))
            .toggleStyle(.checkbox)
    }

    private func kindBinding(_ path: WritableKeyPath<GuardPreferences, FourFingerSwipeAction>) -> Binding<FourFingerSwipeAction.Kind> {
        Binding(
            get: { settings.preferences[keyPath: path].kind },
            set: { kind in
                var value = settings.preferences[keyPath: path]
                value.kind = kind
                // 처음 사용자 지정을 고르면 바로 실행되는 ⌘ 조합과 첫 키로 시작한다.
                if kind == .custom, value.modifiers & 7 == 0 { value.modifiers = FourFingerSwipeAction.commandBit }
                settings.preferences[keyPath: path] = value
            })
    }

    private func keyBinding(_ path: WritableKeyPath<GuardPreferences, FourFingerSwipeAction>) -> Binding<Int> {
        Binding(
            get: { settings.preferences[keyPath: path].keyCode },
            set: { code in
                var value = settings.preferences[keyPath: path]
                value.keyCode = code
                settings.preferences[keyPath: path] = value
            })
    }
}
