import Combine
import Foundation
import HTTHTDCore

struct TrackpadEdgeSlot: Codable, Identifiable, Equatable {
    var id = UUID()
    var action = TrackpadEdgeAction()
}

struct TrackpadEdgeSettings: Codable, Equatable {
    static let maxSlots = 4

    var enabled = false
    /// 상단 탭. 왼쪽부터의 순서이며 비어 있으면 상단 탭은 꺼짐.
    var slots: [TrackpadEdgeSlot] = []
    /// 오른쪽 가장자리가 조절할 확장 디스플레이 UUID. 비어 있으면 연결된 모든 확장 디스플레이.
    var rightDisplayKeys: [String] = []
}

/// 이 Mac에만 저장한다(디스플레이 식별자·앱 경로가 들어간다).
@MainActor
final class TrackpadEdgePreferences: ObservableObject {
    static let shared = TrackpadEdgePreferences()
    private static let key = "TrackpadEdge.preferences.v1"
    /// 기존 설정과 섞이지 않게 영역 크기는 따로 저장한다.
    private static let sizesKey = "TrackpadEdge.zoneSizes.v1"

    @Published var value: TrackpadEdgeSettings {
        didSet {
            guard value != oldValue, let data = try? JSONEncoder().encode(value) else { return }
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    @Published var sizes: TrackpadEdgeSizes {
        didSet {
            guard sizes != oldValue, let data = try? JSONEncoder().encode(sizes) else { return }
            UserDefaults.standard.set(data, forKey: Self.sizesKey)
        }
    }

    private init() {
        sizes = UserDefaults.standard.data(forKey: Self.sizesKey)
            .flatMap { try? JSONDecoder().decode(TrackpadEdgeSizes.self, from: $0) }?.clamped ?? .standard
        var stored = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(TrackpadEdgeSettings.self, from: $0) } ?? TrackpadEdgeSettings()
        stored.slots = Array(stored.slots.prefix(TrackpadEdgeSettings.maxSlots))
        value = stored
    }

    func addSlot() {
        guard value.slots.count < TrackpadEdgeSettings.maxSlots else { return }
        value.slots.append(TrackpadEdgeSlot())
    }

    func removeSlot(_ id: UUID) {
        value.slots.removeAll { $0.id == id }
    }

    /// `id` 칸을 `target` 칸의 자리로 옮긴다.
    func moveSlot(_ id: UUID, to target: UUID) {
        guard id != target,
              let from = value.slots.firstIndex(where: { $0.id == id }),
              let to = value.slots.firstIndex(where: { $0.id == target }) else { return }
        var slots = value.slots
        slots.insert(slots.remove(at: from), at: to)
        value.slots = slots
    }
}
