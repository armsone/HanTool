import Combine
import Foundation
import SwiftUI

/// '밝기 전환' 한 단계. 값은 0~100%, 1% 간격.
struct TrackpadBrightnessPreset: Codable, Identifiable, Equatable {
    var id = UUID()
    var main: Int
    /// 확장 화면 공통 값. nil이면 따로 정하지 않은 확장 화면은 밝기를 유지한다.
    var extended: Int?
    /// 화면별 확장 값. 키는 디스플레이 UUID이며 화면 이름·경로는 저장하지 않는다.
    var perDisplay: [String: Int]?

    static func clamped(_ percent: Int) -> Int {
        min(100, max(0, percent))
    }

    func percent(forExtended key: String) -> Int? {
        perDisplay?[key] ?? extended
    }

    var summary: String {
        var parts = ["주 \(main)%"]
        if let extended { parts.append("확장 \(extended)%") }
        if let perDisplay, !perDisplay.isEmpty {
            parts.append("확장 화면별 " + perDisplay.sorted { $0.key < $1.key }.map { "\($0.value)%" }.joined(separator: "/"))
        } else if extended == nil {
            parts.append("확장 유지")
        }
        return parts.joined(separator: " · ")
    }
}

/// 상단 칸 설정(TrackpadEdge.preferences.v1)과 별도의 키에 저장한다. 편집은 저장만 하며 화면은 바꾸지 않는다.
@MainActor
final class TrackpadBrightnessPresets: ObservableObject {
    static let shared = TrackpadBrightnessPresets()
    private static let key = "TrackpadEdge.brightnessPresets.v1"
    private static let unreadableKey = "TrackpadEdge.brightnessPresets.v1.unreadable"

    /// 저장한 적이 없을 때만 보여 주는 예시.
    private static var examples: [TrackpadBrightnessPreset] {
        [.init(main: 80, extended: 100), .init(main: 100, extended: 100), .init(main: 5, extended: 5)]
    }

    @Published var steps: [TrackpadBrightnessPreset] {
        didSet {
            guard steps != oldValue, let data = try? JSONEncoder().encode(steps) else { return }
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    /// 마지막으로 적용하거나 저장한 단계(실행 중에만 기억).
    private var lastApplied: UUID?

    private init() {
        guard let data = UserDefaults.standard.data(forKey: Self.key) else {
            steps = Self.examples
            return
        }
        guard let stored = try? JSONDecoder().decode([TrackpadBrightnessPreset].self, from: data) else {
            // 읽지 못한 저장 내용은 덮어쓰기 전에 따로 남긴다.
            UserDefaults.standard.set(data, forKey: Self.unreadableKey)
            steps = []
            return
        }
        steps = stored.map {
            TrackpadBrightnessPreset(id: $0.id, main: TrackpadBrightnessPreset.clamped($0.main),
                                     extended: $0.extended.map(TrackpadBrightnessPreset.clamped),
                                     perDisplay: $0.perDisplay?.mapValues(TrackpadBrightnessPreset.clamped))
        }
    }

    func addStep() {
        var step = steps.last ?? .init(main: 50)
        step.id = UUID()
        steps.append(step)
    }

    func removeStep(_ id: UUID) {
        steps.removeAll { $0.id == id }
    }

    /// 지금 화면 밝기를 읽어 새 단계를 끝에 추가한다. 화면은 바꾸지 않는다.
    func saveCurrent(display: TrackpadDisplayControl, selected: [String]) -> String {
        func read(_ target: TrackpadDisplayControl.Display) -> Int? {
            display.readLevel(of: target).map { TrackpadBrightnessPreset.clamped(Int(($0 * 100).rounded())) }
        }
        guard let mainDisplay = display.targets(rightSide: false, selected: selected).first,
              let main = read(mainDisplay) else {
            return "주 화면 밝기를 읽지 못해 저장하지 않았습니다."
        }
        // 확장이 없으면 targets가 주 화면을 돌려주므로 걸러 낸다.
        let extended = display.targets(rightSide: true, selected: selected).filter { !$0.isMain }
        var values: [String: Int] = [:]
        var lines = ["주 \(mainDisplay.name): \(main)%"]
        for target in extended {
            if let value = read(target) {
                values[target.key] = value
                lines.append("확장 \(target.name): \(value)%")
            } else {
                lines.append("확장 \(target.name): 읽기 실패, 저장 안 함")
            }
        }
        if extended.isEmpty { lines.append("확장 디스플레이 없음: 주 화면만 저장") }

        var step = TrackpadBrightnessPreset(main: main)
        // 모두 읽었고 값이 같으면 공통 값 하나, 그 밖에는 읽은 화면만 각각 저장한다.
        if values.count == extended.count, Set(values.values).count == 1 {
            step.extended = values.values.first
        } else if !values.isEmpty {
            step.perDisplay = values
        }
        steps.append(step)
        lastApplied = step.id
        return (["밝기 프리셋 \(steps.count)단계 저장됨"] + lines).joined(separator: "\n")
    }

    /// 탭 한 번에 다음 단계를 적용하고 HUD에 보일 결과를 돌려준다.
    /// 첫 단계 차례인데 화면이 이미 그 값이면 다음 단계로 넘어간다.
    func applyNext(display: TrackpadDisplayControl, selected: [String]) -> String {
        guard !steps.isEmpty else {
            return "저장된 밝기 전환 단계가 없습니다. 이 칸에 길게 대면 현재 밝기를 저장합니다."
        }
        let main = display.targets(rightSide: false, selected: selected)
        // 확장이 없으면 targets가 주 화면을 돌려주므로 걸러 낸다.
        let extended = display.targets(rightSide: true, selected: selected).filter { !$0.isMain }
        func targets(_ step: TrackpadBrightnessPreset) -> [(display: TrackpadDisplayControl.Display, percent: Int)] {
            main.map { ($0, step.main) } + extended.compactMap { item in
                step.percent(forExtended: item.key).map { (item, $0) }
            }
        }

        var index = steps.firstIndex { $0.id == lastApplied }.map { ($0 + 1) % steps.count } ?? 0
        if index == 0, steps.count > 1,
           targets(steps[0]).allSatisfy({ abs(display.level(of: $0.display) - Float($0.percent) / 100) < 0.008 }) {
            index = 1
        }
        let step = steps[index]

        var succeeded = 0
        var failed = 0
        let lines = targets(step).map { item -> String in
            let role = item.display.isMain ? "주" : "확장"
            guard let level = display.setLevel(Float(item.percent) / 100, of: item.display, dimFloor: 0.05) else {
                failed += 1
                return "\(role) \(item.display.name): \(item.percent)% 적용 실패"
            }
            succeeded += 1
            let method = item.display.hardware ? "밝기" : "소프트웨어 감광"
            return "\(role) \(item.display.name): \(method) \(Int((level * 100).rounded()))%"
        }
        if succeeded > 0 { lastApplied = step.id }

        let result = failed == 0 ? "" : (succeeded == 0 ? " 실패" : " 일부 실패")
        var header = ["밝기 전환 \(index + 1)/\(steps.count)\(result) — \(step.summary)"]
        if extended.isEmpty { header.append("확장 디스플레이 없음: 주 화면만 조절") }
        return (header + lines).joined(separator: "\n")
    }
}

/// 트랙패드 설정 안의 '밝기 전환' 단계 편집.
struct TrackpadBrightnessPresetsView: View {
    @ObservedObject private var presets = TrackpadBrightnessPresets.shared
    @State private var displays: [TrackpadDisplayControl.Display] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("밝기 전환 단계: \(presets.steps.count)개")
                Spacer()
                Button("단계 추가") { presets.addStep() }
            }
            Text("저장: ⌘+좌우 가장자리로 밝기를 맞춘 뒤 ‘밝기 전환’ 칸에 ⌘를 누른 채 손가락 하나를 가만히 약 0.7초 댑니다.\n전환: 같은 칸을 짧게 탭하면 아래 순서로 순환합니다(화면이 이미 1단계 값이면 2단계).\n편집은 즉시 저장되며 화면은 바뀌지 않습니다. 확장 값이 ‘유지’인 화면은 밝기를 그대로 둡니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if presets.steps.isEmpty {
                Text("저장된 단계가 없습니다.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(presets.steps.enumerated()), id: \.element.id) { index, step in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("\(index + 1)단계").frame(width: 48, alignment: .leading)
                        Text("주")
                        percentField(mainBinding(step.id), label: "\(index + 1)단계 주 밝기")
                        Text("확장").padding(.leading, 8)
                        optionalField(extendedBinding(step.id), empty: "유지", initial: step.main,
                                      label: "\(index + 1)단계 확장 밝기")
                        Spacer()
                        Button(role: .destructive) { presets.removeStep(step.id) } label: { Image(systemName: "trash") }
                            .help("이 단계 삭제")
                            .accessibilityLabel("\(index + 1)단계 삭제")
                    }
                    ForEach(displayRows(step), id: \.key) { row in
                        HStack(spacing: 8) {
                            Text(row.title).font(.caption)
                            optionalField(displayBinding(step.id, row.key),
                                          empty: step.extended == nil ? "유지" : "공통 값", initial: step.extended ?? step.main,
                                          label: "\(index + 1)단계 \(row.title) 밝기")
                        }
                        .padding(.leading, 56)
                    }
                }
            }
        }
        .onAppear { displays = TrackpadEdgeController.shared.display.displays() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            displays = TrackpadEdgeController.shared.display.displays()
        }
    }

    /// 저장된 화면별 값과, 확장이 여러 대면 연결된 화면.
    private func displayRows(_ step: TrackpadBrightnessPreset) -> [(key: String, title: String)] {
        let extended = displays.filter { !$0.isMain }
        let stored = step.perDisplay ?? [:]
        var rows = extended.enumerated()
            .filter { extended.count > 1 || stored[$0.element.key] != nil }
            .map { (key: $0.element.key, title: "확장 \($0.offset + 1) (\($0.element.name))") }
        let connected = Set(extended.map(\.key))
        rows += stored.keys.filter { !connected.contains($0) }.sorted().enumerated()
            .map { (key: $0.element, title: "연결 안 된 확장 \($0.offset + 1)") }
        return rows
    }

    private func mainBinding(_ id: UUID) -> Binding<Int> {
        Binding(
            get: { presets.steps.first { $0.id == id }?.main ?? 100 },
            set: { value in
                guard let index = presets.steps.firstIndex(where: { $0.id == id }) else { return }
                presets.steps[index].main = TrackpadBrightnessPreset.clamped(value)
            })
    }

    private func extendedBinding(_ id: UUID) -> Binding<Int?> {
        Binding(
            get: { presets.steps.first { $0.id == id }?.extended },
            set: { value in
                guard let index = presets.steps.firstIndex(where: { $0.id == id }) else { return }
                presets.steps[index].extended = value.map(TrackpadBrightnessPreset.clamped)
            })
    }

    private func displayBinding(_ id: UUID, _ key: String) -> Binding<Int?> {
        Binding(
            get: { presets.steps.first { $0.id == id }?.perDisplay?[key] },
            set: { value in
                guard let index = presets.steps.firstIndex(where: { $0.id == id }) else { return }
                var values = presets.steps[index].perDisplay ?? [:]
                values[key] = value.map(TrackpadBrightnessPreset.clamped)
                presets.steps[index].perDisplay = values.isEmpty ? nil : values
            })
    }

    private func percentField(_ value: Binding<Int>, label: String) -> some View {
        HStack(spacing: 2) {
            TextField("", value: value, format: .number)
                .multilineTextAlignment(.trailing)
                .frame(width: 44)
                .accessibilityLabel(label)
            Text("%")
            Stepper("", value: value, in: 0...100)
                .labelsHidden()
                .accessibilityLabel(label)
        }
    }

    @ViewBuilder
    private func optionalField(_ value: Binding<Int?>, empty: String, initial: Int, label: String) -> some View {
        if value.wrappedValue != nil {
            percentField(Binding(get: { value.wrappedValue ?? initial }, set: { value.wrappedValue = $0 }), label: label)
            Button { value.wrappedValue = nil } label: { Image(systemName: "xmark.circle") }
                .help("값 지우기(\(empty))")
                .accessibilityLabel("\(label) 지우기")
        } else {
            Text(empty).foregroundStyle(.secondary)
            Button("값 지정") { value.wrappedValue = initial }
                .accessibilityLabel("\(label) 지정")
        }
    }
}
