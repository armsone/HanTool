import SwiftUI
import WebKit
import AppKit
import Foundation
import CryptoKit
import ObjectiveC

// MARK: - Address-scoped persistence

enum PageRefreshKey {
    static func fingerprint(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", Int($0)) }.joined()
    }
}

enum PageRefreshDefaults {
    private static let intervalPrefix = "PageRefresh.interval.v1."

    static func interval(for url: URL) -> TimeInterval? {
        let key = intervalPrefix + PageRefreshKey.fingerprint(for: url)
        guard let value = HTDBrowserDefaults.standard.object(forKey: key) as? NSNumber else { return nil }
        let seconds = value.doubleValue
        return seconds > 0 ? seconds : nil
    }

    static func setInterval(_ seconds: TimeInterval, for url: URL) {
        let key = intervalPrefix + PageRefreshKey.fingerprint(for: url)
        HTDBrowserDefaults.standard.set(seconds, forKey: key)
    }

    static func removeInterval(for url: URL) {
        let key = intervalPrefix + PageRefreshKey.fingerprint(for: url)
        HTDBrowserDefaults.standard.removeObject(forKey: key)
    }
}

enum PageRefreshFormatter {
    static func string(from seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let minutes = total / 60
        let remainder = total % 60
        return String(format: "%02d:%02d", minutes, remainder)
    }
}

struct PageRefreshPopoverView: View {
    private static let presetMinutes = [1, 5, 9, 29]
    private static let minSeconds = 1
    private static let maxSeconds = 3600
    private static let defaultSeconds = 300

    @ObservedObject private var coordinator: PageRefreshCoordinator
    private let onDismiss: () -> Void

    @State private var isCustomExpanded = false
    @State private var sliderSeconds: Int

    init(coordinator: PageRefreshCoordinator, onDismiss: @escaping () -> Void) {
        self.coordinator = coordinator
        self.onDismiss = onDismiss
        let raw = coordinator.displayInterval ?? TimeInterval(Self.defaultSeconds)
        let clamped = min(Self.maxSeconds, max(Self.minSeconds, Int(raw.rounded())))
        self._sliderSeconds = State(initialValue: clamped)
    }

    private var selectedPresetMinutes: Int? {
        guard let interval = coordinator.displayInterval else { return nil }
        let rounded = Int(interval.rounded())
        guard rounded > 0, rounded % 60 == 0 else { return nil }
        let minutes = rounded / 60
        return Self.presetMinutes.contains(minutes) ? minutes : nil
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { Double(sliderSeconds) },
            set: { newValue in
                sliderSeconds = min(Self.maxSeconds, max(Self.minSeconds, Int(newValue.rounded())))
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("반복 새로고침")
                .font(.headline)

            HStack(spacing: 8) {
                ForEach(Self.presetMinutes, id: \.self) { minutes in
                    presetButton(for: minutes)
                }
            }

            if isCustomExpanded {
                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text(formattedDuration(sliderSeconds))
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()

                    HStack(spacing: 8) {
                        Button {
                            sliderSeconds = max(Self.minSeconds, sliderSeconds - 1)
                        } label: {
                            Image(systemName: "minus")
                                .frame(width: 14, height: 16)
                        }
                        .buttonStyle(.bordered)
                        .disabled(sliderSeconds <= Self.minSeconds)
                        .accessibilityLabel("1초 줄이기")

                        Slider(
                            value: sliderBinding,
                            in: Double(Self.minSeconds)...Double(Self.maxSeconds)
                        )

                        Button {
                            sliderSeconds = min(Self.maxSeconds, sliderSeconds + 1)
                        } label: {
                            Image(systemName: "plus")
                                .frame(width: 14, height: 16)
                        }
                        .buttonStyle(.bordered)
                        .disabled(sliderSeconds >= Self.maxSeconds)
                        .accessibilityLabel("1초 늘리기")
                    }

                    HStack {
                        Text("1초")
                        Spacer()
                        Text("1시간")
                    }
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
            }

            HStack {
                Button(isCustomExpanded ? "직접 설정 닫기" : "직접 설정…") {
                    isCustomExpanded.toggle()
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)

                Spacer()

                Button("끄기", role: .destructive) {
                    coordinator.clearInterval()
                    onDismiss()
                }

                if isCustomExpanded {
                    Button("적용") {
                        coordinator.applyInterval(TimeInterval(sliderSeconds))
                        onDismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func formattedDuration(_ seconds: Int) -> String {
        if seconds >= Self.maxSeconds {
            return "1시간"
        }
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes == 0 {
            return "\(remainder)초"
        }
        if remainder == 0 {
            return "\(minutes)분"
        }
        return "\(minutes)분 \(remainder)초"
    }

    @ViewBuilder
    private func presetButton(for minutes: Int) -> some View {
        let action = {
            coordinator.applyInterval(TimeInterval(minutes * 60))
            onDismiss()
        }
        if selectedPresetMinutes == minutes {
            Button("\(minutes)분", action: action)
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
        } else {
            Button("\(minutes)분", action: action)
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Shared settings UI

struct PageRefreshSettingsView: View {
    private static let presetMinutes = [1, 5, 9, 29]
    private static let minSeconds = 1
    private static let maxSeconds = 3600
    private static let defaultSeconds = 300

    @ObservedObject private var coordinator: PageRefreshCoordinator
    private let showsCloseButton: Bool
    private let onModeChange: (() -> Void)?
    private let onDismiss: () -> Void

    @State private var isCustomExpanded = false
    @State private var sliderSeconds: Int

    init(
        coordinator: PageRefreshCoordinator,
        showsCloseButton: Bool = false,
        onModeChange: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.coordinator = coordinator
        self.showsCloseButton = showsCloseButton
        self.onModeChange = onModeChange
        self.onDismiss = onDismiss
        let raw = coordinator.displayInterval ?? TimeInterval(Self.defaultSeconds)
        let clamped = min(Self.maxSeconds, max(Self.minSeconds, Int(raw.rounded())))
        self._sliderSeconds = State(initialValue: clamped)
    }

    private var selectedPresetMinutes: Int? {
        guard let interval = coordinator.displayInterval else { return nil }
        let rounded = Int(interval.rounded())
        guard rounded > 0, rounded % 60 == 0 else { return nil }
        let minutes = rounded / 60
        return Self.presetMinutes.contains(minutes) ? minutes : nil
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { Double(sliderSeconds) },
            set: { newValue in
                sliderSeconds = min(Self.maxSeconds, max(Self.minSeconds, Int(newValue.rounded())))
            }
        )
    }

    var body: some View {
        HStack(spacing: 4) {
            if isCustomExpanded {
                Button("뒤로") {
                    isCustomExpanded = false
                    onModeChange?()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button {
                    sliderSeconds = max(Self.minSeconds, sliderSeconds - 1)
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 10, height: 10)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(sliderSeconds <= Self.minSeconds)
                .accessibilityLabel("1초 줄이기")

                Slider(
                    value: sliderBinding,
                    in: Double(Self.minSeconds)...Double(Self.maxSeconds)
                )
                .controlSize(.mini)
                .frame(minWidth: 64, maxWidth: 120)

                Button {
                    sliderSeconds = min(Self.maxSeconds, sliderSeconds + 1)
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 10, height: 10)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(sliderSeconds >= Self.maxSeconds)
                .accessibilityLabel("1초 늘리기")

                Text(formattedDuration(sliderSeconds))
                    .font(.caption2.monospacedDigit())
                    .lineLimit(1)
                    .frame(minWidth: 42, alignment: .trailing)

                Button("적용") {
                    coordinator.applyInterval(TimeInterval(sliderSeconds))
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            } else {
                ForEach(Self.presetMinutes, id: \.self) { minutes in
                    presetButton(for: minutes)
                }

                Button("직접 설정") {
                    isCustomExpanded = true
                    onModeChange?()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("끄기", role: .destructive) {
                    coordinator.clearInterval()
                    onDismiss()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if showsCloseButton {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .controlSize(.mini)
                .accessibilityLabel("타이머 설정 닫기")
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func formattedDuration(_ seconds: Int) -> String {
        if seconds >= Self.maxSeconds {
            return "1시간"
        }
        let minutes = seconds / 60
        let remainder = seconds % 60
        if minutes == 0 {
            return "\(remainder)초"
        }
        if remainder == 0 {
            return "\(minutes)분"
        }
        return "\(minutes)분 \(remainder)초"
    }

    @ViewBuilder
    private func presetButton(for minutes: Int) -> some View {
        let action = {
            coordinator.applyInterval(TimeInterval(minutes * 60))
            onDismiss()
        }
        if selectedPresetMinutes == minutes {
            Button("\(minutes)분", action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        } else {
            Button("\(minutes)분", action: action)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }
}

// MARK: - Coordinator

@MainActor
final class PageRefreshCoordinator: NSObject, ObservableObject {
    weak var model: LoginBrowserModel?

    private(set) var isTimerActive = false
    private(set) var remaining: TimeInterval = 0

    private static let intervalChangeNotification =
        Notification.Name("PageRefresh.intervalChange")
    private static var ephemeralIntervals: [String: TimeInterval] = [:]

    private var timer: Timer?
    private var monitorTimer: Timer?
    private var cycleStartedAt = Date()
    private var cycleInterval: TimeInterval = 0
    private var currentURL: URL?
    private var generation = 0
    private var isEvaluatingReload = false
    var displayTick: (() -> Void)?
    var menuConfiguration: PageRefreshMenuMarker.Configuration?
    private var intervalChangeObserver: NSObjectProtocol?

    override init() {
        super.init()
        intervalChangeObserver = NotificationCenter.default.addObserver(
            forName: PageRefreshCoordinator.intervalChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleIntervalChange(notification)
            }
        }
    }

    deinit {
        if let intervalChangeObserver {
            NotificationCenter.default.removeObserver(intervalChangeObserver)
        }
        timer?.invalidate()
        monitorTimer?.invalidate()
    }

    static func coordinator(for model: LoginBrowserModel) -> PageRefreshCoordinator {
        if let existing = objc_getAssociatedObject(model, &PageRefreshCoordinatorKey) as? PageRefreshCoordinator {
            return existing
        }
        let coordinator = PageRefreshCoordinator()
        coordinator.model = model
        objc_setAssociatedObject(model, &PageRefreshCoordinatorKey, coordinator, .OBJC_ASSOCIATION_RETAIN)
        coordinator.startMonitoring()
        coordinator.currentURLDidChange(model.webView?.url ?? model.currentURL)
        return coordinator
    }

    var displayInterval: TimeInterval? {
        if isTimerActive { return cycleInterval }
        guard let url = currentURL else { return nil }
        return resolvedInterval(for: url)
    }

    func applyInterval(_ seconds: TimeInterval) {
        guard let model else { return }
        guard let url = model.webView?.url ?? model.currentURL, isHTTPURL(url) else { return }
        let normalized = max(1, Int(seconds.rounded()))
        let fingerprint = PageRefreshKey.fingerprint(for: url)
        if canPersistSettings {
            Self.ephemeralIntervals.removeValue(forKey: fingerprint)
            PageRefreshDefaults.setInterval(TimeInterval(normalized), for: url)
        } else {
            Self.ephemeralIntervals[fingerprint] = TimeInterval(normalized)
        }
        currentURL = url
        startCycle(TimeInterval(normalized))
        notifyIntervalChange()
    }

    func clearInterval() {
        stopCycle()
        guard let model else { return }
        guard let url = model.webView?.url ?? model.currentURL, isHTTPURL(url) else { return }
        let fingerprint = PageRefreshKey.fingerprint(for: url)
        Self.ephemeralIntervals.removeValue(forKey: fingerprint)
        if canPersistSettings {
            PageRefreshDefaults.removeInterval(for: url)
        }
        notifyIntervalChange()
    }

    private func notifyIntervalChange() {
        NotificationCenter.default.post(
            name: PageRefreshCoordinator.intervalChangeNotification,
            object: self,
            userInfo: nil
        )
    }

    private func handleIntervalChange(_ notification: Notification) {
        if let source = notification.object as? PageRefreshCoordinator, source === self { return }
        syncCurrentURLInterval()
    }

    private func syncCurrentURLInterval() {
        guard let url = currentURL else {
            if isTimerActive { stopCycle() }
            return
        }
        guard isHTTPURL(url) else {
            if isTimerActive { stopCycle() }
            return
        }
        if let seconds = resolvedInterval(for: url) {
            let normalized = max(1, seconds)
            if !isTimerActive || abs(cycleInterval - normalized) > 0.001 {
                startCycle(normalized)
            }
        } else if isTimerActive {
            stopCycle()
            remaining = 0
        }
    }

    private var canPersistSettings: Bool {
        guard let model, let webView = model.webView else { return false }
        return model.usesPrimaryStore && webView.configuration.websiteDataStore.isPersistent
    }

    private func startMonitoring() {
        guard monitorTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkNavigation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        monitorTimer = timer
    }

    private func checkNavigation() {
        guard let model else {
            stopMonitoring()
            return
        }
        currentURLDidChange(model.webView?.url ?? model.currentURL)
    }

    func currentURLDidChange(_ url: URL?) {
        guard let url else {
            if currentURL != nil || isTimerActive {
                stopCycle()
                currentURL = nil
            }
            return
        }
        guard isHTTPURL(url) else {
            if currentURL != nil || isTimerActive {
                stopCycle()
                currentURL = nil
            }
            return
        }
        if let currentURL, sameURL(currentURL, url) {
            if !isTimerActive, let seconds = resolvedInterval(for: url) {
                startCycle(seconds)
            }
            return
        }
        stopCycle()
        self.currentURL = url
        if let seconds = resolvedInterval(for: url) {
            startCycle(seconds)
        } else {
            remaining = 0
        }
    }

    private func stopMonitoring() {
        monitorTimer?.invalidate()
        monitorTimer = nil
    }

    private func resolvedInterval(for url: URL) -> TimeInterval? {
        let fingerprint = PageRefreshKey.fingerprint(for: url)
        if let saved = Self.ephemeralIntervals[fingerprint] { return saved }
        return PageRefreshDefaults.interval(for: url)
    }

    private func startCycle(_ seconds: TimeInterval) {
        timer?.invalidate()
        generation += 1
        isEvaluatingReload = false
        cycleInterval = max(1, seconds)
        cycleStartedAt = Date()
        remaining = cycleInterval
        isTimerActive = true
        let token = generation
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick(token: token)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        displayTick?()
    }

    private func stopCycle() {
        generation += 1
        isEvaluatingReload = false
        timer?.invalidate()
        timer = nil
        isTimerActive = false
        remaining = 0
        displayTick?()
    }

    private func tick(token: Int) {
        guard token == generation, isTimerActive else { return }
        let elapsed = Date().timeIntervalSince(cycleStartedAt)
        guard elapsed < cycleInterval else {
            if !isEvaluatingReload {
                evaluateReload()
            }
            return
        }
        remaining = cycleInterval - elapsed
        displayTick?()
    }

    private func restartCycle() {
        guard isTimerActive else { return }
        cycleStartedAt = Date()
        remaining = cycleInterval
        displayTick?()
    }

    private func evaluateReload() {
        guard isTimerActive, let model, let webView = model.webView,
              let url = currentURL, isHTTPURL(url) else {
            stopCycle()
            return
        }
        guard !model.isLoading else {
            restartCycle()
            return
        }
        guard !isEvaluatingReload else { return }
        isEvaluatingReload = true
        let token = generation
        webView.evaluateJavaScript(Self.formDirtyScript) { [weak self] result, error in
            Task { @MainActor in
                guard let self,
                      self.generation == token else { return }
                self.isEvaluatingReload = false
                guard self.isTimerActive,
                      self.currentURL.map({ self.sameURL($0, url) }) == true,
                      self.model?.webView === webView,
                      let liveURL = webView.url,
                      self.sameURL(liveURL, url) else { return }
                if error != nil {
                    self.restartCycle()
                    return
                }
                guard let isDirty = result as? Bool else {
                    self.restartCycle()
                    return
                }
                if isDirty {
                    self.restartCycle()
                    return
                }
                guard let model = self.model, !model.isLoading else {
                    self.restartCycle()
                    return
                }
                guard self.isHTTPURL(url) else {
                    self.stopCycle()
                    return
                }
                self.restartCycle()
                model.reload()
            }
        }
    }

    private func sameURL(_ first: URL, _ second: URL) -> Bool {
        guard first.scheme?.lowercased() == second.scheme?.lowercased(),
              first.host?.lowercased() == second.host?.lowercased(),
              first.port == second.port else { return false }
        return first.absoluteString == second.absoluteString
    }

    private func isHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static let formDirtyScript = """
    (() => {
      const dirty = (el) => {
        if (!el || el.disabled) return false;
        const tag = el.tagName;
        if (tag === 'TEXTAREA') return el.value !== el.defaultValue;
        if (el.type === 'checkbox' || el.type === 'radio') return el.checked !== el.defaultChecked;
        if (el.type === 'file') return !!(el.files && el.files.length);
        if (el.type === 'submit' || el.type === 'button' || el.type === 'reset' || el.type === 'image') return false;
        if (tag === 'SELECT') return el.value !== el.defaultValue;
        return el.value !== el.defaultValue;
      };
      for (const form of document.forms) {
        for (const element of form.elements) {
          if (dirty(element)) return true;
        }
      }
      return false;
    })()
    """
}

private var PageRefreshCoordinatorKey: UInt8 = 0

// MARK: - Main toolbar button

final class PageRefreshControl: NSButton {
    private var longPressTimer: Timer?
    private var isMouseDown = false
    private var didLongPress = false

    var onShortClick: (() -> Void)?
    var onLongPress: (() -> Void)?
    weak var coordinator: PageRefreshCoordinator?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isBordered = false
        setButtonType(.momentaryChange)
        imagePosition = .imageOnly
    }

    deinit {
        longPressTimer?.invalidate()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, event.buttonNumber == 0 else {
            super.mouseDown(with: event)
            return
        }
        didLongPress = false
        isMouseDown = true
        longPressTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
            guard let self, self.isMouseDown, !self.didLongPress else { return }
            self.didLongPress = true
            self.onLongPress?()
        }
        RunLoop.main.add(timer, forMode: .common)
        longPressTimer = timer
    }

    override func mouseUp(with event: NSEvent) {
        guard event.buttonNumber == 0, isMouseDown else { return }
        longPressTimer?.invalidate()
        longPressTimer = nil
        let wasLongPress = didLongPress
        isMouseDown = false
        didLongPress = false
        if !wasLongPress {
            onShortClick?()
        }
    }

    @MainActor
    func updateAppearance(for model: LoginBrowserModel) {
        let loading = model.isLoading
        let symbol = loading ? "xmark" : "arrow.clockwise"
        let label = loading ? "불러오기 중지" : "새로 고침"
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        toolTip = label
        setAccessibilityLabel(label)
        setAccessibilityRole(.button)
        coordinator = PageRefreshCoordinator.coordinator(for: model)
    }
}

struct PageRefreshButton: NSViewRepresentable {
    @ObservedObject private var model: LoginBrowserModel
    private let isEnabled: Bool
    private let onLongPress: () -> Void
    private let shortAction: () -> Void

    init(
        model: LoginBrowserModel,
        isEnabled: Bool,
        onLongPress: @escaping () -> Void = {},
        shortAction: @escaping () -> Void
    ) {
        self.model = model
        self.isEnabled = isEnabled
        self.onLongPress = onLongPress
        self.shortAction = shortAction
    }

    func makeNSView(context: Context) -> PageRefreshControl {
        PageRefreshMenuObserver.shared.install()
        let control = PageRefreshControl()
        MainActor.assumeIsolated {
            control.onShortClick = shortAction
            control.isEnabled = isEnabled
            control.onLongPress = onLongPress
            control.coordinator = PageRefreshCoordinator.coordinator(for: model)
            control.updateAppearance(for: model)
        }
        return control
    }

    func updateNSView(_ control: PageRefreshControl, context: Context) {
        PageRefreshMenuObserver.shared.install()
        MainActor.assumeIsolated {
            control.onShortClick = shortAction
            control.isEnabled = isEnabled
            control.onLongPress = onLongPress
            control.coordinator = PageRefreshCoordinator.coordinator(for: model)
            control.updateAppearance(for: model)
        }
    }
}

// MARK: - Menu item

enum PageRefreshMenuMarker {
    private static let visibleTitle = "타이머 설정"
    private static let sentinel: Character = "\u{2063}"
    private static let zeroBit: Character = "\u{200B}"
    private static let oneBit: Character = "\u{2060}"

    struct Configuration {
        var isLoginEnabled: () -> Bool
        var isLoginEligible: () -> Bool
        var toggleLogin: () -> Void
    }

    private final class WeakCoordinatorBox {
        weak var coordinator: PageRefreshCoordinator?

        init(_ coordinator: PageRefreshCoordinator) {
            self.coordinator = coordinator
        }
    }

    private static var coordinators: [UUID: WeakCoordinatorBox] = [:]

    static func markerTitle(for tabID: UUID) -> String {
        var encoded = String()
        encoded.reserveCapacity(128)
        withUnsafeBytes(of: tabID.uuid) { bytes in
            for byte in bytes {
                for shift in stride(from: 7, through: 0, by: -1) {
                    let bit = (byte >> shift) & 1
                    encoded.append(bit == 0 ? zeroBit : oneBit)
                }
            }
        }
        return "\(visibleTitle)\(sentinel)\(encoded)"
    }

    static func tabID(from title: String) -> UUID? {
        let prefix = "\(visibleTitle)\(sentinel)"
        guard title.hasPrefix(prefix) else { return nil }
        let payload = title.dropFirst(prefix.count)
        guard payload.count == 128 else { return nil }

        var bytes = [UInt8](repeating: 0, count: 16)
        var bitIndex = 0
        for ch in payload {
            let bit: UInt8
            if ch == zeroBit {
                bit = 0
            } else if ch == oneBit {
                bit = 1
            } else {
                return nil
            }
            bytes[bitIndex / 8] = (bytes[bitIndex / 8] << 1) | bit
            bitIndex += 1
        }
        let uuid: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: uuid)
    }

    @MainActor
    static func configure(tabID: UUID,
                          coordinator: PageRefreshCoordinator,
                          isLoginEnabled: @escaping () -> Bool,
                          isLoginEligible: @escaping () -> Bool,
                          toggleLogin: @escaping () -> Void) {
        coordinators = coordinators.filter { $0.value.coordinator != nil }
        coordinator.menuConfiguration = Configuration(
            isLoginEnabled: isLoginEnabled,
            isLoginEligible: isLoginEligible,
            toggleLogin: toggleLogin
        )
        coordinators[tabID] = WeakCoordinatorBox(coordinator)
    }

    static func coordinator(for tabID: UUID) -> PageRefreshCoordinator? {
        guard let box = coordinators[tabID] else { return nil }
        if box.coordinator == nil {
            coordinators.removeValue(forKey: tabID)
            return nil
        }
        return box.coordinator
    }
}

final class PageRefreshMenuSegmentView: NSView {
    var onPress: (() -> Void)?
    var onHoverChanged: (() -> Void)?
    var isInteractive = true {
        didSet { updateAppearance() }
    }
    var isHovered = false {
        didSet {
            updateAppearance()
            onHoverChanged?()
        }
    }

    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.masksToBounds = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isInteractive else { return }
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseUp(with event: NSEvent) {
        guard isInteractive, event.buttonNumber == 0 else { return }
        let location = convert(event.locationInWindow, from: nil)
        guard bounds.contains(location) else { return }
        onPress?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    func updateAppearance() {
        if isHovered && isInteractive {
            layer?.backgroundColor = NSColor.selectedContentBackgroundColor.cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isInteractive else { return false }
        onPress?()
        return true
    }
}

private final class MenuHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class PageRefreshMenuItemView: NSView {
    private let loginSegment = PageRefreshMenuSegmentView()
    private let checkmarkLabel = NSTextField(labelWithString: "")
    private let loginLabel = NSTextField(labelWithString: "탭을 열어 둔 동안 로그인 유지")
    private let timerSegment = PageRefreshMenuSegmentView()
    private let timerLabel = NSTextField(labelWithString: "자동 새로고침…")

    private weak var coordinator: PageRefreshCoordinator?
    private var isLoginOn = false
    private var isLoginEnabledProvider: (() -> Bool)?
    private var onToggleLogin: (() -> Void)?
    private var isShowingSettings = false
    private var settingsHostingView: MenuHostingView<PageRefreshSettingsView>?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(coordinator: PageRefreshCoordinator?,
         configuration: PageRefreshMenuMarker.Configuration?) {
        self.coordinator = coordinator
        self.isLoginOn = configuration?.isLoginEnabled() ?? false
        self.isLoginEnabledProvider = configuration?.isLoginEnabled
        self.onToggleLogin = configuration?.toggleLogin
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 26))
        autoresizingMask = [.width]

        let menuFont = NSFont.menuFont(ofSize: 0)
        checkmarkLabel.font = menuFont
        checkmarkLabel.alignment = .center
        loginLabel.font = menuFont
        loginLabel.lineBreakMode = .byTruncatingTail
        timerLabel.font = menuFont
        timerLabel.alignment = .right

        loginSegment.isInteractive = configuration?.isLoginEligible() ?? false
        loginSegment.setAccessibilityElement(true)
        loginSegment.setAccessibilityRole(.checkBox)
        loginSegment.setAccessibilityLabel("탭을 열어 둔 동안 로그인 유지")
        loginSegment.onPress = { [weak self] in
            self?.toggleLoginTapped()
        }
        loginSegment.onHoverChanged = { [weak self] in
            self?.updateColors()
        }
        loginSegment.addSubview(checkmarkLabel)
        loginSegment.addSubview(loginLabel)
        addSubview(loginSegment)

        timerSegment.isInteractive = true
        timerSegment.setAccessibilityElement(true)
        timerSegment.setAccessibilityRole(.button)
        timerSegment.setAccessibilityLabel("반복 새로고침 간격 설정")
        timerSegment.onPress = { [weak self] in
            self?.openSettingsTapped()
        }
        timerSegment.onHoverChanged = { [weak self] in
            self?.updateColors()
        }
        timerSegment.addSubview(timerLabel)
        addSubview(timerSegment)

        coordinator?.displayTick = { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshTimerTitle()
            }
        }

        refreshCheckmark()
        refreshTimerTitle()
        updateColors()
        let fittingWidth = max(300, 30 + loginLabel.intrinsicContentSize.width + 16 + timerLabel.intrinsicContentSize.width + 14)
        frame = NSRect(x: 0, y: 0, width: fittingWidth, height: 26)
        layoutSegments()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layoutSegments()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func layoutSegments() {
        let rowHeight: CGFloat = 26
        let pillHeight: CGFloat = 22
        let pillY = bounds.height - rowHeight + (rowHeight - pillHeight) / 2
        let sideInset: CGFloat = 5
        let rightInset: CGFloat = sideInset + 3
        let timerTextWidth = timerDisplayWidth()
        let timerPillWidth = timerTextWidth + 18
        let timerPillX = max(180, bounds.width - rightInset - timerPillWidth)
        timerSegment.frame = NSRect(x: timerPillX, y: pillY, width: timerPillWidth, height: pillHeight)

        let labelHeight = ceil(loginLabel.intrinsicContentSize.height)
        let labelY = floor((pillHeight - labelHeight) / 2)
        timerLabel.frame = NSRect(x: 9, y: labelY, width: timerTextWidth, height: labelHeight)

        let loginPillWidth = max(80, timerPillX - sideInset - 8)
        loginSegment.frame = NSRect(x: sideInset, y: pillY, width: loginPillWidth, height: pillHeight)

        let checkWidth: CGFloat = 14
        checkmarkLabel.frame = NSRect(x: 15.5 - sideInset - checkWidth / 2, y: labelY, width: checkWidth, height: labelHeight)
        let textX = 28 - sideInset
        loginLabel.frame = NSRect(x: textX, y: labelY, width: max(0, loginPillWidth - textX - 6), height: labelHeight)

        if isShowingSettings, let settingsHostingView {
            settingsHostingView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: rowHeight)
        }
    }

    private func timerDisplayWidth() -> CGFloat {
        let font = timerLabel.font ?? NSFont.menuFont(ofSize: 0)
        let sampleWidth = ("88:88" as NSString).size(withAttributes: [.font: font]).width
        let currentWidth = timerLabel.intrinsicContentSize.width
        return ceil(max(currentWidth, sampleWidth)) + 4
    }

    private func updateColors() {
        let loginTextColor: NSColor
        if !loginSegment.isInteractive {
            loginTextColor = .disabledControlTextColor
        } else if loginSegment.isHovered {
            loginTextColor = .selectedMenuItemTextColor
        } else {
            loginTextColor = .labelColor
        }
        checkmarkLabel.textColor = loginTextColor
        loginLabel.textColor = loginTextColor

        timerLabel.textColor = timerSegment.isHovered ? .selectedMenuItemTextColor : .labelColor
    }

    private func refreshCheckmark() {
        checkmarkLabel.stringValue = isLoginOn ? "✓" : ""
        loginSegment.setAccessibilityValue(isLoginOn ? 1 : 0)
    }

    private func refreshTimerTitle() {
        if let coordinator, coordinator.isTimerActive {
            timerLabel.stringValue = PageRefreshFormatter.string(from: coordinator.remaining)
        } else {
            timerLabel.stringValue = "자동 새로고침…"
        }
        layoutSegments()
    }

    private func toggleLoginTapped() {
        guard loginSegment.isInteractive else { return }
        onToggleLogin?()
        isLoginOn = isLoginEnabledProvider?() ?? !isLoginOn
        refreshCheckmark()
    }

    private func openSettingsTapped() {
        guard coordinator != nil else { return }
        if isShowingSettings {
            hideSettings()
        } else {
            showSettings()
        }
    }

    private func showSettings() {
        guard let coordinator else { return }
        isShowingSettings = true
        loginSegment.isHidden = true
        timerSegment.isHidden = true
        if settingsHostingView == nil {
            let view = PageRefreshSettingsView(
                coordinator: coordinator,
                showsCloseButton: true,
                onDismiss: { [weak self] in
                    self?.hideSettings()
                }
            )
            let hosting = MenuHostingView(rootView: view)
            addSubview(hosting)
            settingsHostingView = hosting
        }
        settingsHostingView?.isHidden = false
        layoutSegments()
    }

    private func hideSettings() {
        isShowingSettings = false
        settingsHostingView?.isHidden = true
        loginSegment.isHidden = false
        timerSegment.isHidden = false
        layoutSegments()
    }
}

final class PageRefreshMenuObserver {
    static let shared = PageRefreshMenuObserver()
    private var installed = false

    private init() {}

    func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                self?.handleMenuTracking(notification)
            }
        }
    }

    @MainActor
    private func handleMenuTracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        MenuPairRow.install(in: menu)
        guard let (item, tabID) = findMarkerItem(in: menu) else { return }
        replaceMarkerItem(item, tabID: tabID, in: menu)
    }

    private func findMarkerItem(in menu: NSMenu) -> (NSMenuItem, UUID)? {
        for item in menu.items {
            if let tabID = PageRefreshMenuMarker.tabID(from: item.title) {
                return (item, tabID)
            }
            if let submenu = item.submenu,
               let found = findMarkerItem(in: submenu) {
                return found
            }
        }
        return nil
    }

    @MainActor
    private func replaceMarkerItem(_ item: NSMenuItem, tabID: UUID, in menu: NSMenu) {
        let coordinator = PageRefreshMenuMarker.coordinator(for: tabID)
        let configuration = coordinator?.menuConfiguration
        item.view = PageRefreshMenuItemView(
            coordinator: coordinator,
            configuration: configuration
        )
    }
}
