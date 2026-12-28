import HTTHTDCore
import SwiftUI

/// '제스쳐 › 트랙패드'의 가장자리 조작 설정.
struct TrackpadEdgeSettingsView: View {
    @ObservedObject private var preferences = TrackpadEdgePreferences.shared
    @ObservedObject private var controller = TrackpadEdgeController.shared
    @State private var displays: [TrackpadDisplayControl.Display] = []

    private var slots: [TrackpadEdgeSlot] { preferences.value.slots }

    var body: some View {
        GroupBox("트랙패드 가장자리 (⌘ + 한 손가락)") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("가장자리 조작 사용", isOn: $preferences.value.enabled)
                    .toggleStyle(.switch)
                Text("상태: \(controller.status)").font(.caption).foregroundStyle(.secondary)
                diagram
                sizeControls
                Text("""
                ⌘만 누른 채 손가락 하나를 트랙패드 가장자리(끝선에서 안쪽으로 위·아래는 세로 길이의 \(preferences.sizes.topBottom)%, 왼쪽·오른쪽은 가로 길이의 \(preferences.sizes.leftRight)%) 안에 새로 올리세요. 끝선에 절반쯤 걸쳐도 되고, 다른 앱에서도 동작합니다.
                • 왼쪽 위아래: 주 디스플레이 밝기  • 오른쪽 위아래: 확장 디스플레이 밝기(없으면 주 디스플레이)
                • 아래 좌우: 시스템 음량(오른쪽이 크게)  • 상단: 짧게 한 번 탭하면 그 칸의 동작 실행(‘밝기 전환’ 칸은 가만히 길게 대면 현재 밝기 저장)
                모서리는 대각선을 경계로, 영역 폭에 비해 더 가까운 변의 조작이 됩니다. 상단 탭이 0개면 위쪽 모서리도 좌우 밝기입니다.
                ⌘를 떼거나, 손가락을 더 올리거나, 키를 누르면 취소됩니다. 좌우 밝기·아래 음량을 조절하는 동안의 클릭과 끌기는 무시되며 조절이 이어집니다(손쉬운 사용 권한이 없으면 클릭이 전달되고 취소됩니다). 상단 탭 접촉은 클릭하면 취소됩니다. 가운데에서 시작하면 가장자리로 들어와도 조작은 실행하지 않습니다.
                """)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                Text("⌘만 누른 한 손가락이 가장자리에 있으면(가운데에서 들어오거나 손가락을 먼저 대도) 포인터를 숨기고 그 자리에 고정합니다. 가장자리를 벗어나거나 손 또는 ⌘를 떼면 다시 나타납니다. 가장자리에서 뗄 때는 신호 누락에 대비해 최대 0.2초 뒤에 나타날 수 있습니다.")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()
                topTabs
                Divider()
                TrackpadBrightnessPresetsView()
                Divider()
                displaySection
                Text("제한: 기본(내장) 트랙패드에서만 인식합니다. 손쉬운 사용 권한이 없거나 시스템 상황에 따라서는 포인터가 잠깐 흔들릴 수 있습니다. 밝기 조절을 지원하지 않는 화면은 백라이트가 아닌 소프트웨어 감광이며(가장자리 밀기는 최소 20%, '밝기 전환' 단계는 최소 5%), 화면 구성 변경·잠자기·기능 끄기·한툴 종료 시 원래대로 돌아갑니다. '탭하여 클릭'의 ⌘클릭 막기는 손쉬운 사용 권한이 있을 때만 동작합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        .onAppear { displays = controller.display.displays() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            displays = controller.display.displays()
        }
    }

    private var diagram: some View {
        let width: CGFloat = 420
        let height: CGFloat = 262
        let size = CGSize(width: width, height: height)
        let count = slots.count
        return ZStack(alignment: .topLeading) {
            ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                zone(slot.action.kind == .none ? "탭 \(index + 1)" : "\(index + 1). \(slot.action.name)",
                     .top(index), size: size)
            }
            zone("주\n밝기\n↕", .left, size: size)
            zone("확장\n밝기\n↕", .right, size: size)
            zone("음량 ↔", .bottom, size: size)
            Text(count == 0 ? "상단 탭 꺼짐 · 가운데: 평소대로" : "가운데: 평소대로")
                .font(.caption).foregroundStyle(.secondary)
                .frame(width: width, height: height)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary, lineWidth: 1.5))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("트랙패드 도식: 위·아래 가장자리 세로 \(preferences.sizes.topBottom)%, 왼쪽·오른쪽 가장자리 가로 \(preferences.sizes.leftRight)%, 상단 탭 \(count)칸, 왼쪽 주 밝기, 오른쪽 확장 밝기, 아래 음량")
    }

    private var sizeControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            sizeSlider("위·아래", axis: "세로", value: $preferences.sizes.topBottom)
            sizeSlider("왼쪽·오른쪽", axis: "가로", value: $preferences.sizes.leftRight)
            Button("영역 크기 기본값으로") { preferences.sizes = .standard }
                .disabled(preferences.sizes == .standard)
                .frame(maxWidth: .infinity)
        }
        .frame(width: 420)
    }

    private func sizeSlider(_ title: String, axis: String, value: Binding<Int>) -> some View {
        HStack(spacing: 8) {
            Text(title).frame(width: 80, alignment: .leading)
            Slider(value: Binding(get: { Double(value.wrappedValue) },
                                  set: { value.wrappedValue = Int($0.rounded()) }),
                   in: Double(TrackpadEdgeSizes.range.lowerBound)...Double(TrackpadEdgeSizes.range.upperBound),
                   step: 1)
                .accessibilityLabel("\(title) 터치 영역 크기")
                .accessibilityValue("\(axis) 길이의 \(value.wrappedValue)%")
            Text("\(axis) \(value.wrappedValue)%")
                .monospacedDigit()
                .frame(width: 64, alignment: .trailing)
        }
    }

    private func zone(_ text: String, _ zone: TrackpadEdgeZone, size: CGSize) -> some View {
        let points = TrackpadEdgeGeometry.outline(of: zone, topCount: slots.count, sizes: preferences.sizes)
            .map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
        let shape = Path { path in
            path.addLines(points)
            path.closeSubpath()
        }
        let bounds = shape.boundingRect
        return ZStack(alignment: .topLeading) {
            shape.fill(Color.accentColor.opacity(0.2))
            shape.stroke(Color.accentColor.opacity(0.35), lineWidth: 0.5)
            Text(text)
                .font(.caption2)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .frame(width: bounds.width, height: bounds.height)
                // 영역이 글자보다 훨씬 작으면 겹쳐 보이지 않게 숨긴다.
                .opacity(min(bounds.width, bounds.height) < 12 ? 0 : 1)
                .offset(x: bounds.minX, y: bounds.minY)
        }
    }

    private var topTabs: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("상단 탭: \(slots.isEmpty ? "꺼짐" : "\(slots.count)개")")
                Spacer()
                Button("탭 추가") { preferences.addSlot() }
                    .disabled(slots.count >= TrackpadEdgeSettings.maxSlots)
            }
            Text("상단 영역은 등록한 탭 개수(최대 \(TrackpadEdgeSettings.maxSlots)개)만큼 똑같이 나뉘며, 0개면 비활성입니다. ≡ 손잡이를 끌어 순서를 바꿉니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if slots.contains(where: { $0.action.kind == .toggleMute }) {
                Text("기능에서 ‘음소거 전환’을 선택하면 탭할 때마다 소리가 꺼지거나 원래 음량으로 돌아옵니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 20)
                        .contentShape(Rectangle())
                        .draggable(slot.id.uuidString)
                        .help("끌어서 순서 바꾸기")
                        .accessibilityLabel("\(index + 1)번째 칸 순서 변경 손잡이")
                    Text("\(index + 1)").frame(width: 16)
                    TrackpadEdgeActionPicker(action: actionBinding(slot.id))
                        .frame(maxWidth: 320)
                    Spacer()
                    Button { preferences.moveSlot(slot.id, to: slots[index - 1].id) } label: { Image(systemName: "arrow.left") }
                        .disabled(index == 0)
                        .help("왼쪽으로")
                        .accessibilityLabel("\(index + 1)번째 칸 왼쪽으로 이동")
                    Button { preferences.moveSlot(slot.id, to: slots[index + 1].id) } label: { Image(systemName: "arrow.right") }
                        .disabled(index == slots.count - 1)
                        .help("오른쪽으로")
                        .accessibilityLabel("\(index + 1)번째 칸 오른쪽으로 이동")
                    Button(role: .destructive) { preferences.removeSlot(slot.id) } label: { Image(systemName: "trash") }
                        .help("이 탭 삭제")
                        .accessibilityLabel("\(index + 1)번째 칸 삭제")
                }
                .contentShape(Rectangle())
                .dropDestination(for: String.self) { items, _ in
                    guard let id = items.first.flatMap(UUID.init(uuidString:)) else { return false }
                    preferences.moveSlot(id, to: slot.id)
                    return true
                }
            }
        }
    }

    private var displaySection: some View {
        let extended = displays.filter { !$0.isMain }
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(displays) { display in
                Text("\(display.isMain ? "주" : "확장"): \(display.name) — \(display.hardware ? "실제 밝기 조절" : "소프트웨어 감광 대안")")
                    .font(.caption)
            }
            if extended.isEmpty {
                Text("확장 디스플레이가 없어 양쪽 모두 주 디스플레이를 조절합니다.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("오른쪽 가장자리가 조절할 화면(하나도 고르지 않으면 모두)").font(.caption).foregroundStyle(.secondary)
                ForEach(extended) { display in
                    Toggle(display.name, isOn: Binding(
                        get: { preferences.value.rightDisplayKeys.contains(display.key) },
                        set: { on in
                            preferences.value.rightDisplayKeys.removeAll { $0 == display.key }
                            if on { preferences.value.rightDisplayKeys.append(display.key) }
                        }))
                    .toggleStyle(.checkbox)
                }
            }
        }
    }

    private func actionBinding(_ id: UUID) -> Binding<TrackpadEdgeAction> {
        Binding(
            get: { preferences.value.slots.first { $0.id == id }?.action ?? TrackpadEdgeAction() },
            set: { action in
                guard let index = preferences.value.slots.firstIndex(where: { $0.id == id }) else { return }
                preferences.value.slots[index].action = action
            })
    }
}
