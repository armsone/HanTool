import SwiftUI
import HTTThemeCore
import AppKit

/// 브라우저 '클립보드' 화면 상단의 설정 도구 막대. 설정은 버튼/메뉴로 바꾸며 아래 기록 목록은 가려지지 않는다.
public struct ClipboardHistorySettingsView: View {
    @ObservedObject private var store = ClipboardHistoryStore.shared
    @ObservedObject private var shortcut = ClipboardHistoryShortcut.shared
    @ObservedObject private var prefs = ClipboardPanelPreferences.shared
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.colorScheme) private var systemColorScheme

    @State private var showingClearConfirmation = false
    @State private var showingLimitShrinkWarning = false
    @State private var pendingConfig: ClipboardHistoryConfig?

    public init() {}

    private var palette: HTTThemePalette {
        appearance.palette(for: systemColorScheme)
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            // 넓은 폭: 그룹별 메뉴를 모두 노출
            HStack(spacing: 8) {
                themeMenu.fixedSize()
                customColorWell
                retentionMenu.fixedSize()
                storageMenu.fixedSize()
                shortcutMenu.fixedSize()
                Spacer(minLength: 8)
                popupButton
            }
            // 좁은 폭: '더 보기' 메뉴 하나로 묶음
            HStack(spacing: 8) {
                Menu {
                    themeMenu
                    retentionMenu
                    storageMenu
                    shortcutMenu
                } label: {
                    Label("더 보기", systemImage: shortcut.isAccessibilityTrusted ? "ellipsis.circle" : "exclamationmark.triangle")
                }
                .fixedSize()
                .accessibilityLabel("클립보드 설정 더 보기")
                customColorWell
                Spacer(minLength: 8)
                popupButton
            }
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.bg)
        .onAppear { shortcut.checkAccessibility() }
        .alert("클립보드를 모두 삭제하시겠습니까?", isPresented: $showingClearConfirmation) {
            Button("취소", role: .cancel) {}
            Button("모두 삭제", role: .destructive) {
                store.clearAllHistory()
            }
        } message: {
            Text("한툴에 저장된 텍스트 및 이미지 기록이 영구적으로 삭제됩니다. 시스템의 현재 클립보드 내용은 보존됩니다.")
        }
        .alert("보관 한도 축소 안내", isPresented: $showingLimitShrinkWarning) {
            Button("취소", role: .cancel) {
                pendingConfig = nil
            }
            Button("적용", role: .destructive) {
                if let cfg = pendingConfig {
                    store.config = cfg
                }
                pendingConfig = nil
            }
        } message: {
            Text("보관 한도를 줄이면 한도를 초과하는 오래된 기록(텍스트 및 이미지)이 자동으로 정리될 수 있습니다. 계속 진행하시겠습니까?")
        }
    }

    // MARK: - Theme & Appearance
    private var themeMenu: some View {
        Menu {
            Picker("배경 테마", selection: $prefs.useCustomColor) {
                Text("기본 앱 테마").tag(false)
                Text("사용자 지정 색상").tag(true)
            }
            .pickerStyle(.inline)

            // 배경 불투명도 (10% ~ 100%, 5% 단위)
            Picker("배경 불투명도: \(Int(round(prefs.opacity * 100)))%", selection: Binding<Int>(
                get: { Int(round(prefs.opacity * 20)) * 5 },
                set: { prefs.opacity = Double($0) / 100 }
            )) {
                ForEach(Array(stride(from: 10, through: 100, by: 5)), id: \.self) { percent in
                    Text("\(percent)%").tag(percent)
                }
            }
            .pickerStyle(.menu)
        } label: {
            Label("테마", systemImage: "paintpalette")
        }
        .help("클립보드 배경 테마와 불투명도")
    }

    @ViewBuilder
    private var customColorWell: some View {
        if prefs.useCustomColor {
            ColorPicker("사용자 지정 배경색", selection: Binding<Color>(
                get: { color(from: prefs.customColorHex) },
                set: { newColor in
                    prefs.customColorHex = hexString(from: newColor)
                }
            ), supportsOpacity: false)
            .labelsHidden()
            .help("사용자 지정 배경색 선택")
            .accessibilityLabel("사용자 지정 배경색 선택")
        }
    }

    // MARK: - Retention Settings
    private var retentionMenu: some View {
        Menu {
            Picker("텍스트 최대 보관 수: \(store.config.maxTextCount)개", selection: configBinding(\.maxTextCount)) {
                Text("50개").tag(50)
                Text("100개 (기본)").tag(100)
                Text("200개").tag(200)
                Text("500개").tag(500)
                Text("1,000개").tag(1000)
            }
            .pickerStyle(.menu)

            Picker("이미지 최대 보관 수: \(store.config.maxImageCount)개", selection: configBinding(\.maxImageCount)) {
                Text("20개").tag(20)
                Text("50개 (기본)").tag(50)
                Text("100개").tag(100)
                Text("200개").tag(200)
            }
            .pickerStyle(.menu)

            Picker("보관 기간: \(retentionPeriodString(store.config.retentionDays))", selection: configBinding(\.retentionDays)) {
                Text("7일").tag(7)
                Text("14일").tag(14)
                Text("30일 (기본)").tag(30)
                Text("90일").tag(90)
                Text("영구 보관").tag(0)
            }
            .pickerStyle(.menu)

            Picker("최대 디스크 용량 (이미지 캐시): \(store.config.maxDiskUsageMB) MB", selection: configBinding(\.maxDiskUsageMB)) {
                Text("200 MB").tag(200)
                Text("500 MB (기본)").tag(500)
                Text("1 GB").tag(1000)
                Text("2 GB").tag(2000)
            }
            .pickerStyle(.menu)
        } label: {
            Label("보관 한도", systemImage: "clock.arrow.circlepath")
        }
        .help("보관 개수, 기간, 디스크 용량")
    }

    // MARK: - Usage & Clear History
    private var storageMenu: some View {
        let textCount = store.items.filter { $0.type == .text }.count
        let imageCount = store.items.filter { $0.type == .image }.count
        let totalDiskBytes = store.items.compactMap { $0.fileSize }.reduce(0, +)
        let diskFormatted = ByteCountFormatter.string(fromByteCount: totalDiskBytes, countStyle: .file)

        return Menu {
            Text("저장 항목 \(store.items.count)개 (텍스트 \(textCount)개, 이미지 \(imageCount)개)")
            Text("이미지 파일 디스크 합계: \(diskFormatted)")
            Text("경로: ~/Library/Application Support/HanTool/ClipboardImages")
            Divider()
            Button("기록 모두 지우기…", role: .destructive) {
                showingClearConfirmation = true
            }
        } label: {
            Label("저장 관리", systemImage: "internaldrive")
        }
        .help("저장 상태 확인 및 기록 삭제")
    }

    // MARK: - Shortcut & Permission
    private var shortcutMenu: some View {
        Menu {
            Text("단축키: ⇧ Shift 누른 채 + ⌘ Command 연속 2회 탭")
            Text("다른 키나 마우스 클릭 없이 보조키만 탭하세요.")
            Divider()
            if shortcut.isAccessibilityTrusted {
                Text("손쉬운 사용 권한 부여됨")
            } else {
                Text("손쉬운 사용 권한 필요 — 전역 단축키 인식이 제한될 수 있습니다.")
                Text("메뉴 막대 아이콘에서도 언제든 열 수 있습니다.")
                Button("시스템 설정 열기") {
                    openAccessibilityPreferences()
                }
            }
        } label: {
            Label("단축키·권한", systemImage: shortcut.isAccessibilityTrusted ? "keyboard" : "exclamationmark.triangle")
        }
        .help(shortcut.isAccessibilityTrusted ? "호출 단축키 안내" : "손쉬운 사용 권한이 필요합니다")
        .accessibilityLabel(shortcut.isAccessibilityTrusted ? "단축키 및 권한" : "단축키 및 권한, 손쉬운 사용 권한 필요")
    }

    private var popupButton: some View {
        Button {
            ClipboardHistoryPanelController.shared.showAndFocus()
            // 이 화면에서 연 팝업은 복사만 한다: 한툴 자신의 검색 필드 등이 붙여넣기 대상이 되지 않게 해제.
            ClipboardPasteCoordinator.shared.clearPendingTarget()
        } label: {
            Label("클립보드 팝업 열기", systemImage: "macwindow")
        }
        .fixedSize()
        .help("별도의 클립보드 팝업 창을 엽니다 (여기서 열면 선택 항목을 복사만 합니다)")
    }

    private func configBinding(_ keyPath: WritableKeyPath<ClipboardHistoryConfig, Int>) -> Binding<Int> {
        Binding<Int>(
            get: { store.config[keyPath: keyPath] },
            set: { newValue in
                checkAndApplyConfigChange { cfg in
                    cfg[keyPath: keyPath] = newValue
                }
            }
        )
    }

    // MARK: - Helpers
    private func checkAndApplyConfigChange(mutator: (inout ClipboardHistoryConfig) -> Void) {
        var updated = store.config
        let original = store.config
        mutator(&updated)

        // 한도 축소 여부 확인
        let isShrinking = updated.maxTextCount < original.maxTextCount
            || updated.maxImageCount < original.maxImageCount
            || (original.retentionDays == 0 && updated.retentionDays > 0)
            || (original.retentionDays > 0 && updated.retentionDays > 0 && updated.retentionDays < original.retentionDays)
            || updated.maxDiskUsageMB < original.maxDiskUsageMB

        if isShrinking {
            pendingConfig = updated
            showingLimitShrinkWarning = true
        } else {
            store.config = updated
        }
    }

    private func retentionPeriodString(_ days: Int) -> String {
        if days == 0 { return "영구 보관" }
        return "\(days)일"
    }

    private func openAccessibilityPreferences() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func hexString(from color: Color) -> String {
        if let nsColor = NSColor(color).usingColorSpace(.sRGB) {
            let r = Int(round(nsColor.redComponent * 255))
            let g = Int(round(nsColor.greenComponent * 255))
            let b = Int(round(nsColor.blueComponent * 255))
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return "#000000"
    }

    private func color(from hex: String) -> Color {
        let cleanHex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard !cleanHex.isEmpty else { return palette.bg }
        var int: UInt64 = 0
        guard Scanner(string: cleanHex).scanHexInt64(&int) else { return palette.bg }
        let r, g, b: Double
        switch cleanHex.count {
        case 6:
            r = Double((int >> 16) & 0xFF) / 255.0
            g = Double((int >> 8) & 0xFF) / 255.0
            b = Double(int & 0xFF) / 255.0
            return Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
        default:
            return palette.bg
        }
    }
}
