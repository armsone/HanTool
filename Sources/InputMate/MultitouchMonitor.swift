import Darwin
import Foundation

private struct MTPoint {
    var x: Float
    var y: Float
}

private struct MTVector {
    var position: MTPoint
    var velocity: MTPoint
}

private struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var pathIndex: Int32
    var state: UInt32
    var fingerID: Int32
    var handID: Int32
    var normalizedVector: MTVector
    var zTotal: Float
    var field9: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absoluteVector: MTVector
    var field14: Int32
    var field15: Int32
    var zDensity: Float
}

private typealias MTContactCallback = @convention(c) (
    Int32,
    UnsafeMutableRawPointer?,
    Int32,
    Double,
    Int32
) -> Int32

private typealias MTDeviceCreateDefaultFunction = @convention(c) () -> UnsafeMutableRawPointer?
private typealias MTRegisterCallbackFunction = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
private typealias MTUnregisterCallbackFunction = @convention(c) (UnsafeMutableRawPointer, MTContactCallback) -> Void
private typealias MTDeviceStartFunction = @convention(c) (UnsafeMutableRawPointer, Int32) -> Int32
private typealias MTDeviceStopFunction = @convention(c) (UnsafeMutableRawPointer) -> Int32
private typealias MTDeviceReleaseFunction = @convention(c) (UnsafeMutableRawPointer) -> Void

private weak var activeMultitouchMonitor: MultitouchMonitor?

private let multitouchContactCallback: MTContactCallback = { _, touches, count, _, _ in
    guard let touches, count > 0 else {
        activeMultitouchMonitor?.handleFrame([])
        return 0
    }
    let typedTouches = touches.assumingMemoryBound(to: MTTouch.self)
    let values = Array(UnsafeBufferPointer(start: typedTouches, count: Int(count)))
    activeMultitouchMonitor?.handleFrame(values)
    return 0
}

final class MultitouchMonitor {
    enum MonitorError: LocalizedError {
        case frameworkUnavailable
        case missingSymbol(String)
        case trackpadUnavailable
        case startFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .frameworkUnavailable:
                "이 macOS 버전에서 멀티터치 프레임워크를 열 수 없습니다."
            case let .missingSymbol(name):
                "필요한 시스템 함수(\(name))를 찾을 수 없습니다."
            case .trackpadUnavailable:
                "내장 트랙패드를 찾을 수 없습니다."
            case let .startFailed(code):
                "트랙패드 감시를 시작하지 못했습니다. (오류 \(code))"
            }
        }
    }

    enum SwipeDirection { case left, right, up, down }

    var onActivationTouch: ((Double) -> Void)?
    var onFourFingerSwipe: ((SwipeDirection) -> Void)?

    private var swipeEnabled = false
    private var swipeStart: [Int32: MTPoint] = [:]
    private var downFourStart: [MTPoint]?
    private var downLastPoints: [MTPoint]?
    private var fiveTouchStartTime: Double?
    private var swipeInvalid = false
    private var downInvalid = false
    private var swipeFired = false
    private var swipeWasFour = false

    private let lock = NSLock()
    private var activationRegion = ActivationRegion.default
    private var ignoredFingerIDs = Set<Int32>()
    private var activeFingerIDs = Set<Int32>()
    private var isArmed = false
    private var activationEarliestUptime: Double = 0
    private var lastContactTime: Double = 0
    private var recentContactGraceSeconds: Double = 0.080

    private var frameworkHandle: UnsafeMutableRawPointer?
    private var device: UnsafeMutableRawPointer?
    private var unregisterCallback: MTUnregisterCallbackFunction?
    private var stopDevice: MTDeviceStopFunction?
    private var releaseDevice: MTDeviceReleaseFunction?

    var isRunning: Bool { device != nil }

    var hasActiveTouches: Bool {
        lock.withLock {
            if !activeFingerIDs.isEmpty { return true }
            // Grace window (80ms): preserves trackpad contact briefly across frame gaps or lift
            // so physical tap/click tail is still reliably classified as trackpad without blocking mice.
            let now = ProcessInfo.processInfo.systemUptime
            return (now - lastContactTime) < recentContactGraceSeconds
        }
    }

    func start() throws {
        guard device == nil else { return }
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            throw MonitorError.frameworkUnavailable
        }

        do {
            let createDevice: MTDeviceCreateDefaultFunction = try loadSymbol("MTDeviceCreateDefault", from: handle)
            let register: MTRegisterCallbackFunction = try loadSymbol("MTRegisterContactFrameCallback", from: handle)
            let startDevice: MTDeviceStartFunction = try loadSymbol("MTDeviceStart", from: handle)
            let unregister: MTUnregisterCallbackFunction? = try? loadSymbol("MTUnregisterContactFrameCallback", from: handle)
            let stop: MTDeviceStopFunction? = try? loadSymbol("MTDeviceStop", from: handle)
            let release: MTDeviceReleaseFunction? = try? loadSymbol("MTDeviceRelease", from: handle)

            guard let device = createDevice() else {
                throw MonitorError.trackpadUnavailable
            }

            activeMultitouchMonitor = self
            register(device, multitouchContactCallback)
            let result = startDevice(device, 0)
            guard result == 0 else {
                unregister?(device, multitouchContactCallback)
                release?(device)
                activeMultitouchMonitor = nil
                throw MonitorError.startFailed(result)
            }

            frameworkHandle = handle
            self.device = device
            unregisterCallback = unregister
            stopDevice = stop
            releaseDevice = release
        } catch {
            dlclose(handle)
            throw error
        }
    }

    func stop() {
        guard let device else { return }
        lock.withLock {
            isArmed = false
            activationEarliestUptime = 0
            lastContactTime = 0
            ignoredFingerIDs.removeAll()
            activeFingerIDs.removeAll()
            resetSwipe()
        }
        unregisterCallback?(device, multitouchContactCallback)
        _ = stopDevice?(device)
        releaseDevice?(device)
        self.device = nil
        activeMultitouchMonitor = nil
        if let frameworkHandle {
            dlclose(frameworkHandle)
        }
        frameworkHandle = nil
    }

    func setActivationRegion(_ region: ActivationRegion) {
        lock.withLock { activationRegion = region }
    }

    func setFourFingerSwipeEnabled(_ enabled: Bool) {
        lock.withLock {
            swipeEnabled = enabled
            resetSwipe()
        }
    }

    private func resetSwipe() {
        swipeStart.removeAll()
        downFourStart = nil
        downLastPoints = nil
        fiveTouchStartTime = nil
        swipeInvalid = false
        downInvalid = false
        swipeFired = false
        swipeWasFour = false
    }

    /// 정확히 4개 손가락이 같은 방향으로 충분히 이동하고 모아/벌리는 움직임이 아닐 때만 한 번 반환한다.
    private func evaluateSwipe(_ touches: [MTTouch]) -> SwipeDirection? {
        guard swipeEnabled else { return nil }
        if touches.isEmpty { resetSwipe(); return nil }
        if touches.count >= 6 {
            swipeInvalid = true
            downInvalid = true
            fiveTouchStartTime = nil
        } else if touches.count == 5 {
            swipeInvalid = true
            let t = touches[0].timestamp
            if let start = fiveTouchStartTime {
                if (t - start) > 0.060 { downInvalid = true }
            } else {
                fiveTouchStartTime = t
            }
        } else {
            if let start = fiveTouchStartTime {
                if (touches[0].timestamp - start) > 0.060 { downInvalid = true }
                fiveTouchStartTime = nil
            }
        }
        // 손가락별 기준점: 처음 보인 위치를 유지하고, 사라진 손가락 것만 제거한다(일시적 3개 프레임이 전체 기준을 지우지 않게).
        let ids = Set(touches.map(\.fingerID))
        for id in swipeStart.keys where !ids.contains(id) { swipeStart[id] = nil }
        for t in touches where swipeStart[t.fingerID] == nil { swipeStart[t.fingerID] = t.normalizedVector.position }
        guard touches.count == 4 else {
            swipeWasFour = false
            downFourStart = nil
            downLastPoints = nil
            return nil
        }
        guard !swipeFired else { return nil }

        func spread(_ pts: [MTPoint]) -> Float {
            let cx = pts.map(\.x).reduce(0, +) / 4, cy = pts.map(\.y).reduce(0, +) / 4
            return pts.map { hypotf($0.x - cx, $0.y - cy) }.reduce(0, +) / 4
        }

        // 아래 방향: ID 변경 및 잠깐의 5점 구간을 견디기 위해 x순 정렬된 4점 기준 좌표를 별도 유지한다.
        if !downInvalid {
            let sortedNow = touches.sorted { $0.normalizedVector.position.x < $1.normalizedVector.position.x }.map(\.normalizedVector.position)
            let jumped: Bool = {
                guard let prev = downLastPoints else { return false }
                let cxNow = sortedNow.map(\.x).reduce(0, +) / 4
                let cyNow = sortedNow.map(\.y).reduce(0, +) / 4
                let cxPrev = prev.map(\.x).reduce(0, +) / 4
                let cyPrev = prev.map(\.y).reduce(0, +) / 4
                if hypotf(cxNow - cxPrev, cyNow - cyPrev) > 0.06 { return true }
                return zip(sortedNow, prev).contains { hypotf($0.x - $1.x, $0.y - $1.y) > 0.08 }
            }()
            downLastPoints = sortedNow

            if downFourStart == nil || jumped {
                downFourStart = sortedNow
            } else if let downStart = downFourStart {
                let downDxs = zip(sortedNow, downStart).map { $0.x - $1.x }
                let downDys = zip(sortedNow, downStart).map { $0.y - $1.y }
                let downMx = downDxs.reduce(0, +) / 4
                let downMy = downDys.reduce(0, +) / 4
                if downMy < 0, abs(downMy) >= 0.06, abs(downMx) < abs(downMy) * 0.5,
                   abs(spread(sortedNow) - spread(downStart)) < 0.06 {
                    let downCount = downDys.filter { $0 <= -0.035 }.count
                    if downCount >= 3, downDys.allSatisfy({ $0 <= 0.015 }) {
                        swipeFired = true
                        return .down
                    }
                }
            }
        }

        guard !swipeInvalid else { return nil }

        if !swipeWasFour {
            // 4개가 막 갖춰진 프레임: 착지 중 이미 크게 이동한 기준점(스크롤 등)만 현재 위치로 다시 잡는다.
            swipeWasFour = true
            for t in touches {
                let p = t.normalizedVector.position, s0 = swipeStart[t.fingerID]!
                if hypotf(p.x - s0.x, p.y - s0.y) > 0.03 { swipeStart[t.fingerID] = p }
            }
            return nil
        }

        var dxs: [Float] = [], dys: [Float] = []
        for t in touches {
            guard let s0 = swipeStart[t.fingerID] else { return nil }
            dxs.append(t.normalizedVector.position.x - s0.x)
            dys.append(t.normalizedVector.position.y - s0.y)
        }
        let startSpread = spread(touches.map { swipeStart[$0.fingerID]! })
        let nowSpread = spread(touches.map { $0.normalizedVector.position })
        guard abs(nowSpread - startSpread) < 0.06 else { return nil }

        let mx = dxs.reduce(0, +) / 4, my = dys.reduce(0, +) / 4
        let horizontal = abs(mx) > abs(my)
        let values = horizontal ? dxs : dys
        let main = horizontal ? mx : my
        let cross = horizontal ? my : mx
        if !horizontal, main < 0 {
            return nil
        }
        guard abs(main) >= 0.12, abs(cross) < abs(main) * 0.5 else { return nil }
        // 네 손가락 모두 같은 방향이고 각자 충분히 움직여야 한다.
        guard values.allSatisfy({ $0 * main > 0 && abs($0) >= 0.05 }) else { return nil }
        swipeFired = true
        if horizontal { return main > 0 ? .right : .left }
        return main > 0 ? .up : .down
    }

    func arm(earliestActivationUptime: Double = 0) {
        lock.withLock {
            ignoredFingerIDs = activeFingerIDs
            activationEarliestUptime = earliestActivationUptime
            isArmed = true
        }
    }

    func disarm() {
        lock.withLock {
            isArmed = false
            activationEarliestUptime = 0
            ignoredFingerIDs.removeAll()
        }
    }

    fileprivate func handleFrame(_ touches: [MTTouch]) {
        var shouldActivate = false
        var swipe: SwipeDirection?
        let now = ProcessInfo.processInfo.systemUptime

        lock.withLock {
            let currentTouches = touches.filter { $0.state == 3 || $0.state == 4 }
            let currentIDs = Set(currentTouches.map(\.fingerID))
            if currentIDs.isEmpty && !activeFingerIDs.isEmpty {
                lastContactTime = now
            }
            ignoredFingerIDs.formIntersection(currentIDs)

            if isArmed {
                let isEarly = now < activationEarliestUptime
                for touch in currentTouches where touch.state == 3 && !ignoredFingerIDs.contains(touch.fingerID) {
                    let point = NormalizedPoint(
                        x: Double(touch.normalizedVector.position.x),
                        y: Double(touch.normalizedVector.position.y)
                    )
                    if activationRegion.contains(point) {
                        if isEarly {
                            ignoredFingerIDs.insert(touch.fingerID)
                        } else {
                            isArmed = false
                            activationEarliestUptime = 0
                            shouldActivate = true
                            break
                        }
                    }
                }
            }
            activeFingerIDs = currentIDs
            swipe = evaluateSwipe(currentTouches)
        }

        if let swipe {
            DispatchQueue.main.async { [weak self] in
                self?.onFourFingerSwipe?(swipe)
            }
        }

        if shouldActivate {
            DispatchQueue.main.async { [weak self] in
                self?.onActivationTouch?(now)
            }
        }
    }

    private func loadSymbol<T>(_ name: String, from handle: UnsafeMutableRawPointer) throws -> T {
        guard let symbol = dlsym(handle, name) else {
            throw MonitorError.missingSymbol(name)
        }
        return unsafeBitCast(symbol, to: T.self)
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
