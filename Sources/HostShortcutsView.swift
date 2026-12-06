import AppKit
import SwiftUI
import HTTHTDCore

/// 한브라·비서 두 번 누르기 선택. 브라우저 설정과 '제스쳐 › 단축키'가 같은 설정을 보여 준다.
struct DoubleTapShortcutRows: View {
    @ObservedObject private var shortcut = BrowserDoubleTapShortcut.shared

    var body: some View {
        row("한브라 호출", selection: $shortcut.browserModifier)
        row("비서 호출", selection: $shortcut.assistantModifier)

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

/// '제스쳐 › 단축키'의 한툴 공통 부분. 여기서는 단축키를 새로 등록하지 않고, 이미 있는 값과 설정만 보여 준다.
struct HostShortcutsView: View {
    @ObservedObject private var clipboard = ClipboardHistoryShortcut.shared
    @ObservedObject private var input = InputMateCoordinator.shared.settings

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            box("한브라·비서 호출 (바꿀 수 있음)") {
                DoubleTapShortcutRows()
            }

            box("전역 단축키 · 다른 앱에서도 동작 (바꿀 수 없음)") {
                ForEach((NSApp.delegate as? AppDelegate)?.globalShortcuts ?? [], id: \.keys) { item in
                    line(item.keys, "\(item.title)\n상태: \(item.status)")
                }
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

    static func menuShortcuts(in menu: NSMenu? = NSApp.mainMenu) -> [MenuShortcut] {
        var result: [MenuShortcut] = []
        func walk(_ menu: NSMenu, path: String) {
            for item in menu.items where !item.isHidden {
                if let submenu = item.submenu {
                    if submenu !== NSApp.servicesMenu {
                        walk(submenu, path: submenu.title.isEmpty ? "한툴" : submenu.title)
                    }
                } else if !item.keyEquivalent.isEmpty {
                    result.append(MenuShortcut(id: result.count,
                                               keys: keyText(item.keyEquivalent, item.keyEquivalentModifierMask),
                                               title: "\(path) › \(item.title)"))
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
