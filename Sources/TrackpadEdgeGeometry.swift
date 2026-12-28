import CoreGraphics
import Foundation

enum TrackpadEdgeZone: Equatable, Sendable {
    case left, right, bottom
    case top(Int)
}

/// 가장자리 터치 영역 크기(%). 위·아래는 세로 길이, 왼쪽·오른쪽은 가로 길이에 대한 비율이다.
struct TrackpadEdgeSizes: Codable, Equatable, Sendable {
    static let range = 1...25
    static let standard = TrackpadEdgeSizes(topBottom: 20, leftRight: 10)

    var topBottom: Int
    var leftRight: Int

    var clamped: TrackpadEdgeSizes {
        func clamp(_ value: Int) -> Int { min(Self.range.upperBound, max(Self.range.lowerBound, value)) }
        return TrackpadEdgeSizes(topBottom: clamp(topBottom), leftRight: clamp(leftRight))
    }

    /// 위·아래 영역의 높이(정규화).
    var height: Double { Double(topBottom) / 100 }
    /// 왼쪽·오른쪽 영역의 폭(정규화).
    var width: Double { Double(leftRight) / 100 }
}

/// 트랙패드 가장자리 판정. 포인터 고정·조작·설정 도식이 모두 이것만 쓴다.
///
/// - 모든 기종에서 네 변의 끝선(0%)부터 안쪽 `TrackpadEdgeSizes`까지(경계 포함)가 가장자리다.
/// - 모서리처럼 두 변에 함께 속하면 각 변까지 거리를 그 변의 영역 폭으로 나눈 값이 작은 쪽이 가진다
///   (경계는 모서리를 지나는 대각선). 값이 같으면 상단, 왼쪽, 오른쪽, 아래 순이다.
/// - 상단 탭이 0개면 상단은 조작 영역 후보에서 빠져 위쪽 모서리도 좌우 밝기가 된다.
///   (남는 상단 가운데는 조작 없이 포인터만 고정한다.)
/// 입력 좌표는 정규화 값(y는 위가 1)이다.
enum TrackpadEdgeGeometry {
    /// 센서의 `Float` 좌표가 경계선에서 벗어나 보이는 오차.
    private static let tolerance = 1e-6

    static func isInEdge(x: Double, y: Double, sizes: TrackpadEdgeSizes) -> Bool {
        min(x, 1 - x) <= sizes.width + tolerance || min(y, 1 - y) <= sizes.height + tolerance
    }

    static func zone(x: Double, y: Double, topCount: Int, sizes: TrackpadEdgeSizes) -> TrackpadEdgeZone? {
        var candidates: [(zone: TrackpadEdgeZone, distance: Double, size: Double)] = []
        if topCount > 0 {
            let index = min(topCount - 1, max(0, Int(x * Double(topCount))))
            candidates.append((.top(index), 1 - y, sizes.height))
        }
        candidates.append((.left, x, sizes.width))
        candidates.append((.right, 1 - x, sizes.width))
        candidates.append((.bottom, y, sizes.height))
        // `min`은 값이 같으면 앞의 것을 고른다.
        return candidates.filter { $0.distance <= $0.size + tolerance }
            .min { $0.distance / $0.size < $1.distance / $1.size }?.zone
    }

    /// 설정 도식용 영역 외곽선(정규화, 왼쪽 위가 원점). `zone(x:y:topCount:sizes:)`와 같은 규칙이다.
    static func outline(of zone: TrackpadEdgeZone, topCount: Int, sizes: TrackpadEdgeSizes) -> [CGPoint] {
        let w = sizes.width
        let h = sizes.height
        func point(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }
        // 상단이 꺼져 있으면 좌우 영역은 위 끝까지 직각으로 올라간다.
        let topInset = topCount > 0 ? h : 0
        switch zone {
        case .left:
            return [point(0, 0), point(w, topInset), point(w, 1 - h), point(0, 1)]
        case .right:
            return [point(1, 0), point(1, 1), point(1 - w, 1 - h), point(1 - w, topInset)]
        case .bottom:
            return [point(0, 1), point(w, 1 - h), point(1 - w, 1 - h), point(1, 1)]
        case let .top(index):
            guard topCount > 0 else { return [] }
            let start: Double = Double(index) / Double(topCount)
            let end: Double = Double(index + 1) / Double(topCount)
            // 아래 경계가 모서리 대각선에서 꺾이는 지점을 오른쪽부터 넣는다.
            let corners: [Double] = [1 - w, w].filter { $0 > start && $0 < end }
            let xs: [Double] = [end] + corners + [start]
            let lower: [CGPoint] = xs.map { (x: Double) -> CGPoint in point(x, h * min(1, min(x, 1 - x) / w)) }
            let upper: [CGPoint] = [point(start, 0), point(end, 0)]
            return upper + lower
        }
    }
}
