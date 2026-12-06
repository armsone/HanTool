import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Annotation Models

enum CaptureAnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case pen
    case box
    case arrow
    case text

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pen: return "펜"
        case .box: return "사각형"
        case .arrow: return "화살표"
        case .text: return "텍스트"
        }
    }

    var systemImage: String {
        switch self {
        case .pen: return "pencil.tip"
        case .box: return "rectangle"
        case .arrow: return "arrow.up.right"
        case .text: return "textformat"
        }
    }
}

struct CaptureColorPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1.0)
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: Double(red), green: Double(green), blue: Double(blue), opacity: 1.0)
    }

    static let presets: [CaptureColorPreset] = [
        CaptureColorPreset(id: "coral", name: "빨강", red: 0.94, green: 0.27, blue: 0.24),
        CaptureColorPreset(id: "amber", name: "노랑", red: 0.96, green: 0.65, blue: 0.14),
        CaptureColorPreset(id: "blue", name: "파랑", red: 0.18, green: 0.50, blue: 0.95),
        CaptureColorPreset(id: "green", name: "초록", red: 0.16, green: 0.72, blue: 0.39),
        CaptureColorPreset(id: "white", name: "흰색", red: 0.98, green: 0.98, blue: 0.98),
        CaptureColorPreset(id: "ink", name: "검정", red: 0.10, green: 0.11, blue: 0.13)
    ]
}

struct CaptureAnnotationItem: Identifiable, Sendable {
    let id: UUID
    let tool: CaptureAnnotationTool
    /// Normalized coordinates in [0, 1] relative to top-left of the image.
    var points: [CGPoint]
    var startPoint: CGPoint
    var endPoint: CGPoint
    var text: String
    var color: CaptureColorPreset
    /// Relative line width factor; scaled against min(imageWidth, imageHeight) during render.
    var lineWidthPoints: CGFloat
    var fontSizePoints: CGFloat

    init(
        id: UUID = UUID(),
        tool: CaptureAnnotationTool,
        points: [CGPoint] = [],
        startPoint: CGPoint = .zero,
        endPoint: CGPoint = .zero,
        text: String = "",
        color: CaptureColorPreset,
        lineWidthPoints: CGFloat = 4.0,
        fontSizePoints: CGFloat = 22.0
    ) {
        self.id = id
        self.tool = tool
        self.points = points
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.text = text
        self.color = color
        self.lineWidthPoints = lineWidthPoints
        self.fontSizePoints = fontSizePoints
    }
}

struct CaptureImageMetadata: Sendable {
    let sourceLabel: String
    let pixelSize: CGSize
    let pointSize: CGSize
    let backingScale: CGFloat
    let capturedAt: Date
}

// MARK: - Editor State

@MainActor
final class CaptureEditorState: ObservableObject {
    @Published var sourceURL: URL?
    @Published var baseImage: NSImage?
    @Published var metadata: CaptureImageMetadata?

    @Published var selectedTool: CaptureAnnotationTool = .arrow
    @Published var selectedColor: CaptureColorPreset = CaptureColorPreset.presets[0]
    @Published var strokeWidth: CGFloat = 4.0
    @Published var fontSize: CGFloat = 24.0

    @Published var annotations: [CaptureAnnotationItem] = []
    @Published var activeDraft: CaptureAnnotationItem?

    @Published var pendingTextNormalizedPoint: CGPoint?
    @Published var pendingTextDraft: String = ""

    @Published var statusMessage: String?
    @Published var errorMessage: String?

    @Published private(set) var hasSavedToFile: Bool = false
    @Published private(set) var hasUnsavedAnnotationChanges: Bool = false

    var canUndo: Bool {
        !annotations.isEmpty
    }

    var hasUnsavedWork: Bool {
        guard baseImage != nil else { return false }
        return !hasSavedToFile || hasUnsavedAnnotationChanges || pendingTextNormalizedPoint != nil
    }

    func loadCapture(url: URL, image: NSImage, sourceLabel: String, backingScale: CGFloat) {
        let cgSize: CGSize
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cgSize = CGSize(width: cg.width, height: cg.height)
        } else {
            cgSize = image.size
        }

        self.sourceURL = url
        self.baseImage = image
        self.metadata = CaptureImageMetadata(
            sourceLabel: sourceLabel,
            pixelSize: cgSize,
            pointSize: image.size,
            backingScale: max(1.0, backingScale),
            capturedAt: Date()
        )
        self.annotations = []
        self.activeDraft = nil
        self.pendingTextNormalizedPoint = nil
        self.pendingTextDraft = ""
        self.hasSavedToFile = false
        self.hasUnsavedAnnotationChanges = false
        self.errorMessage = nil
        self.statusMessage = "캡처 완료 — 바로 주석을 추가하거나 복사·저장할 수 있습니다."
    }

    func clearCapture() {
        self.sourceURL = nil
        self.baseImage = nil
        self.metadata = nil
        self.annotations = []
        self.activeDraft = nil
        self.pendingTextNormalizedPoint = nil
        self.pendingTextDraft = ""
        self.hasSavedToFile = false
        self.hasUnsavedAnnotationChanges = false
        self.errorMessage = nil
        self.statusMessage = nil
    }

    func addAnnotation(_ item: CaptureAnnotationItem) {
        annotations.append(item)
        hasUnsavedAnnotationChanges = true
        errorMessage = nil
    }

    func undo() {
        guard !annotations.isEmpty else { return }
        annotations.removeLast()
        hasUnsavedAnnotationChanges = true
        statusMessage = "마지막 주석을 실행 취소했습니다."
    }

    func clearAll() {
        guard !annotations.isEmpty else { return }
        annotations.removeAll()
        hasUnsavedAnnotationChanges = true
        statusMessage = "모든 주석을 지웠습니다."
    }

    func commitPendingText() {
        guard let point = pendingTextNormalizedPoint else { return }
        let trimmed = pendingTextDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let item = CaptureAnnotationItem(
                tool: .text,
                startPoint: point,
                endPoint: point,
                text: trimmed,
                color: selectedColor,
                lineWidthPoints: strokeWidth,
                fontSizePoints: fontSize
            )
            addAnnotation(item)
            statusMessage = "텍스트 주석을 추가했습니다."
        }
        pendingTextNormalizedPoint = nil
        pendingTextDraft = ""
    }

    func cancelPendingText() {
        pendingTextNormalizedPoint = nil
        pendingTextDraft = ""
    }

    func copyToClipboard() {
        guard let rendered = renderedImage() else {
            errorMessage = "복사할 이미지가 없습니다. 현재 편집 내용은 그대로 유지됩니다."
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let pngData = renderedPNGData() {
            pasteboard.setData(pngData, forType: .png)
            pasteboard.writeObjects([rendered])
            errorMessage = nil
            statusMessage = "주석이 포함된 PNG 이미지를 클립보드에 복사했습니다."
        } else if pasteboard.writeObjects([rendered]) {
            errorMessage = nil
            statusMessage = "이미지를 클립보드에 복사했습니다."
        } else {
            errorMessage = "클립보드 복사에 실패했습니다. 편집 내용은 유지됩니다."
        }
    }

    func saveWithPanel() {
        guard let pngData = renderedPNGData() else {
            errorMessage = "저장할 이미지를 렌더링할 수 없습니다. 편집 내용은 유지됩니다."
            return
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.title = "스크린샷 PNG 저장"
        panel.prompt = "저장"
        panel.nameFieldStringValue = Self.defaultFileName()

        let response = panel.runModal()
        guard response == .OK, let targetURL = panel.url else {
            // Retain editor state untouched on user cancel.
            statusMessage = "저장을 취소했습니다. 편집 내용은 그대로 유지됩니다."
            return
        }

        do {
            try pngData.write(to: targetURL, options: .atomic)
            hasSavedToFile = true
            hasUnsavedAnnotationChanges = false
            errorMessage = nil
            statusMessage = "저장 완료: \(targetURL.lastPathComponent)"
        } catch {
            errorMessage = "파일을 저장하지 못했습니다(\(error.localizedDescription)). 편집 내용은 유지됩니다."
        }
    }

    func renderedImage() -> NSImage? {
        guard let baseImage else { return nil }
        return HanCaptureAnnotationRenderer.renderImage(
            baseImage: baseImage,
            annotations: annotations,
            backingScale: metadata?.backingScale ?? 2.0
        )
    }

    func renderedPNGData() -> Data? {
        guard let baseImage else { return nil }
        return HanCaptureAnnotationRenderer.renderPNGData(
            baseImage: baseImage,
            annotations: annotations,
            backingScale: metadata?.backingScale ?? 2.0
        )
    }

    private static func defaultFileName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "HanTool-캡처-\(formatter.string(from: Date())).png"
    }
}

// MARK: - High-DPI Retina Annotation Renderer

enum HanCaptureAnnotationRenderer {
    static func aspectFitRect(imageSize: CGSize, in bounds: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        let x = bounds.midX - width * 0.5
        let y = bounds.midY - height * 0.5
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func drawAnnotations(
        _ items: [CaptureAnnotationItem],
        in imageRect: CGRect,
        pixelToPointScale: CGFloat
    ) {
        for item in items {
            drawAnnotation(item, in: imageRect, scaleFactor: pixelToPointScale)
        }
    }

    static func drawAnnotation(
        _ item: CaptureAnnotationItem,
        in rect: CGRect,
        scaleFactor: CGFloat
    ) {
        let color = item.color.nsColor
        let lineWidth = max(1.5, item.lineWidthPoints * scaleFactor)

        func denormalize(_ norm: CGPoint) -> CGPoint {
            CGPoint(
                x: rect.minX + norm.x * rect.width,
                y: rect.minY + norm.y * rect.height
            )
        }

        switch item.tool {
        case .pen:
            guard item.points.count >= 2 else { return }
            let path = NSBezierPath()
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: denormalize(item.points[0]))
            for pt in item.points.dropFirst() {
                path.line(to: denormalize(pt))
            }
            color.setStroke()
            path.stroke()

        case .box:
            let p1 = denormalize(item.startPoint)
            let p2 = denormalize(item.endPoint)
            let boxRect = CGRect(
                x: min(p1.x, p2.x),
                y: min(p1.y, p2.y),
                width: abs(p2.x - p1.x),
                height: abs(p2.y - p1.y)
            )
            guard boxRect.width >= 1 || boxRect.height >= 1 else { return }
            let path = NSBezierPath(roundedRect: boxRect, xRadius: 4.0 * scaleFactor, yRadius: 4.0 * scaleFactor)
            path.lineWidth = lineWidth
            color.setStroke()
            path.stroke()

        case .arrow:
            let p1 = denormalize(item.startPoint)
            let p2 = denormalize(item.endPoint)
            let dx = p2.x - p1.x
            let dy = p2.y - p1.y
            let length = hypot(dx, dy)
            guard length >= 2 else { return }

            let angle = atan2(dy, dx)
            let headLength = max(12.0 * scaleFactor, lineWidth * 3.8)
            let headAngle: CGFloat = .pi / 6.5

            let shaftEnd = CGPoint(
                x: p2.x - cos(angle) * (headLength * 0.65),
                y: p2.y - sin(angle) * (headLength * 0.65)
            )

            let shaft = NSBezierPath()
            shaft.lineWidth = lineWidth
            shaft.lineCapStyle = .round
            shaft.move(to: p1)
            shaft.line(to: shaftEnd)
            color.setStroke()
            shaft.stroke()

            let tipLeft = CGPoint(
                x: p2.x - headLength * cos(angle - headAngle),
                y: p2.y - headLength * sin(angle - headAngle)
            )
            let tipRight = CGPoint(
                x: p2.x - headLength * cos(angle + headAngle),
                y: p2.y - headLength * sin(angle + headAngle)
            )

            let head = NSBezierPath()
            head.move(to: p2)
            head.line(to: tipLeft)
            head.line(to: tipRight)
            head.close()
            color.setFill()
            head.fill()

        case .text:
            guard !item.text.isEmpty else { return }
            let origin = denormalize(item.startPoint)
            let fontSize = max(12.0, item.fontSizePoints * scaleFactor)
            let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
            shadow.shadowBlurRadius = 3.0 * scaleFactor
            shadow.shadowOffset = NSSize(width: 0, height: -1.0 * scaleFactor)

            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .shadow: shadow
            ]

            let nsText = item.text as NSString
            let textSize = nsText.size(withAttributes: attributes)
            let paddingX = 8.0 * scaleFactor
            let paddingY = 4.0 * scaleFactor
            let bgRect = CGRect(
                x: origin.x - paddingX * 0.5,
                y: origin.y - paddingY * 0.5,
                width: textSize.width + paddingX,
                height: textSize.height + paddingY
            )

            // Subtle pill backing so text stays readable on any background.
            let isDarkText = item.color.id == "ink"
            let pillColor = isDarkText
                ? NSColor.white.withAlphaComponent(0.84)
                : NSColor.black.withAlphaComponent(0.62)
            pillColor.setFill()
            NSBezierPath(roundedRect: bgRect, xRadius: 6.0 * scaleFactor, yRadius: 6.0 * scaleFactor).fill()

            nsText.draw(at: origin, withAttributes: attributes)
        }
    }

    static func renderCGImage(
        baseImage: NSImage,
        annotations: [CaptureAnnotationItem],
        backingScale: CGFloat
    ) -> CGImage? {
        guard let cgSource = baseImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        let pixelWidth = cgSource.width
        let pixelHeight = cgSource.height
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }

        let colorSpace = cgSource.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let fullPixelRect = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        ctx.draw(cgSource, in: fullPixelRect)

        // Flip coordinates so normalized [0, 1] top-left coordinates match NSView.isFlipped = true.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: 1, y: -1)

        let previousGraphicsContext = NSGraphicsContext.current
        let flippedGraphicsContext = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.current = flippedGraphicsContext

        let effectiveScale = baseImage.size.width > 0
            ? CGFloat(pixelWidth) / baseImage.size.width
            : max(1.0, backingScale)

        drawAnnotations(annotations, in: fullPixelRect, pixelToPointScale: effectiveScale)

        NSGraphicsContext.current = previousGraphicsContext
        ctx.restoreGState()

        return ctx.makeImage()
    }

    static func renderImage(
        baseImage: NSImage,
        annotations: [CaptureAnnotationItem],
        backingScale: CGFloat
    ) -> NSImage? {
        guard let cgImage = renderCGImage(
            baseImage: baseImage,
            annotations: annotations,
            backingScale: backingScale
        ) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: baseImage.size)
    }

    static func renderPNGData(
        baseImage: NSImage,
        annotations: [CaptureAnnotationItem],
        backingScale: CGFloat
    ) -> Data? {
        guard let cgImage = renderCGImage(
            baseImage: baseImage,
            annotations: annotations,
            backingScale: backingScale
        ) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - AppKit Interactive Annotation Canvas

final class HanCaptureCanvasNSView: NSView {
    weak var state: CaptureEditorState?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var dragStartNormalized: CGPoint?
    private var penPointsNormalized: [CGPoint] = []

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        NSColor(calibratedWhite: 0.14, alpha: 1.0).setFill()
        bounds.fill()

        guard let state, let baseImage = state.baseImage else {
            return
        }

        let insetBounds = bounds.insetBy(dx: 16, dy: 16)
        let imageRect = HanCaptureAnnotationRenderer.aspectFitRect(imageSize: baseImage.size, in: insetBounds)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.set()
        NSColor.clear.setFill()
        NSBezierPath(rect: imageRect).fill()
        NSGraphicsContext.restoreGraphicsState()

        baseImage.draw(
            in: imageRect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high]
        )

        let displayScale = baseImage.size.width > 0 ? (imageRect.width / baseImage.size.width) : 1.0
        var allItems = state.annotations
        if let draft = state.activeDraft {
            allItems.append(draft)
        }
        HanCaptureAnnotationRenderer.drawAnnotations(
            allItems,
            in: imageRect,
            pixelToPointScale: displayScale
        )
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            Task { @MainActor [weak self] in
                self?.state?.undo()
                self?.needsDisplay = true
            }
            return
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let state, let norm = normalizedPoint(for: event) else { return }

        if state.selectedTool == .text {
            state.pendingTextNormalizedPoint = norm
            state.pendingTextDraft = ""
            needsDisplay = true
            return
        }

        dragStartNormalized = norm
        if state.selectedTool == .pen {
            penPointsNormalized = [norm]
            state.activeDraft = CaptureAnnotationItem(
                tool: .pen,
                points: penPointsNormalized,
                color: state.selectedColor,
                lineWidthPoints: state.strokeWidth
            )
        } else {
            state.activeDraft = CaptureAnnotationItem(
                tool: state.selectedTool,
                startPoint: norm,
                endPoint: norm,
                color: state.selectedColor,
                lineWidthPoints: state.strokeWidth
            )
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let state, let start = dragStartNormalized, let norm = normalizedPoint(for: event, clamp: true) else {
            return
        }

        if state.selectedTool == .pen {
            penPointsNormalized.append(norm)
            state.activeDraft = CaptureAnnotationItem(
                tool: .pen,
                points: penPointsNormalized,
                color: state.selectedColor,
                lineWidthPoints: state.strokeWidth
            )
        } else {
            state.activeDraft = CaptureAnnotationItem(
                tool: state.selectedTool,
                startPoint: start,
                endPoint: norm,
                color: state.selectedColor,
                lineWidthPoints: state.strokeWidth
            )
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let state else { return }
        if let draft = state.activeDraft {
            let valid: Bool
            switch draft.tool {
            case .pen:
                valid = draft.points.count >= 2
            case .box, .arrow:
                let dist = hypot(draft.endPoint.x - draft.startPoint.x, draft.endPoint.y - draft.startPoint.y)
                valid = dist > 0.005
            case .text:
                valid = false
            }
            if valid {
                state.addAnnotation(draft)
            }
        }
        state.activeDraft = nil
        dragStartNormalized = nil
        penPointsNormalized = []
        needsDisplay = true
    }

    private func normalizedPoint(for event: NSEvent, clamp: Bool = false) -> CGPoint? {
        guard let baseImage = state?.baseImage else { return nil }
        let local = convert(event.locationInWindow, from: nil)
        let imageRect = HanCaptureAnnotationRenderer.aspectFitRect(
            imageSize: baseImage.size,
            in: bounds.insetBy(dx: 16, dy: 16)
        )
        guard imageRect.width > 0, imageRect.height > 0 else { return nil }

        let nx = (local.x - imageRect.minX) / imageRect.width
        let ny = (local.y - imageRect.minY) / imageRect.height

        if !clamp && (nx < 0 || nx > 1 || ny < 0 || ny > 1) {
            return nil
        }

        return CGPoint(
            x: min(max(nx, 0), 1),
            y: min(max(ny, 0), 1)
        )
    }
}

struct HanCaptureCanvasRepresentable: NSViewRepresentable {
    @ObservedObject var state: CaptureEditorState

    func makeNSView(context: Context) -> HanCaptureCanvasNSView {
        let view = HanCaptureCanvasNSView()
        view.state = state
        return view
    }

    func updateNSView(_ nsView: HanCaptureCanvasNSView, context: Context) {
        nsView.state = state
        nsView.needsDisplay = true
    }
}

// MARK: - SwiftUI Screenshot Editor View

struct HanCaptureEditorView: View {
    @ObservedObject var state: CaptureEditorState
    let onRecapture: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()

            if state.pendingTextNormalizedPoint != nil {
                textInputBar
                Divider()
            }

            ZStack {
                if state.baseImage != nil {
                    HanCaptureCanvasRepresentable(state: state)
                        .accessibilityLabel("스크린샷 주석 편집 캔버스")
                } else {
                    emptyPlaceholder
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            footerBar
        }
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                ForEach(CaptureAnnotationTool.allCases) { tool in
                    Button {
                        state.selectedTool = tool
                        if tool != .text {
                            state.cancelPendingText()
                        }
                    } label: {
                        Label(tool.title, systemImage: tool.systemImage)
                            .labelStyle(.titleAndIcon)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.bordered)
                    .tint(state.selectedTool == tool ? .accentColor : .secondary)
                    .accessibilityLabel("\(tool.title) 도구")
                }
            }

            Divider().frame(height: 20)

            HStack(spacing: 6) {
                ForEach(CaptureColorPreset.presets) { preset in
                    Button {
                        state.selectedColor = preset
                    } label: {
                        Circle()
                            .fill(preset.swiftUIColor)
                            .frame(width: 16, height: 16)
                            .overlay(
                                Circle()
                                    .strokeBorder(
                                        state.selectedColor == preset ? Color.accentColor : Color.primary.opacity(0.25),
                                        lineWidth: state.selectedColor == preset ? 2.5 : 1
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("색상 \(preset.name)")
                }
            }

            Divider().frame(height: 20)

            HStack(spacing: 6) {
                Text("굵기")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("굵기", selection: $state.strokeWidth) {
                    Text("얇게").tag(CGFloat(2.5))
                    Text("보통").tag(CGFloat(4.0))
                    Text("굵게").tag(CGFloat(7.0))
                }
                .labelsHidden()
                .frame(width: 78)
            }

            Spacer()

            Button {
                state.undo()
            } label: {
                Label("실행 취소", systemImage: "arrow.uturn.backward")
            }
            .disabled(!state.canUndo)
            .keyboardShortcut("z", modifiers: .command)

            Button {
                state.clearAll()
            } label: {
                Label("모두 지우기", systemImage: "trash")
            }
            .disabled(!state.canUndo)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var textInputBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.cursor")
                .foregroundStyle(.secondary)
            TextField("캔버스에 넣을 텍스트를 입력하세요", text: $state.pendingTextDraft)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    state.commitPendingText()
                }
            Button("적용") {
                state.commitPendingText()
            }
            .buttonStyle(.borderedProminent)
            Button("취소") {
                state.cancelPendingText()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var emptyPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text("아직 캡처한 이미지가 없습니다")
                .font(.headline)
            Text("위쪽의 전체 화면·창·영역 캡처를 실행하면 이 자리에서 바로 주석을 달고 복사·저장할 수 있습니다.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if let err = state.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if let msg = state.statusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let meta = state.metadata {
                    Text("\(meta.sourceLabel) · \(Int(meta.pixelSize.width))×\(Int(meta.pixelSize.height))px (\(String(format: "%.0fx", meta.backingScale)))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            Button("다시 캡처") {
                onRecapture()
            }

            Button {
                state.copyToClipboard()
            } label: {
                Label("클립보드 복사", systemImage: "doc.on.doc")
            }
            .disabled(state.baseImage == nil)

            Button {
                state.saveWithPanel()
            } label: {
                Label("PNG 저장", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(state.baseImage == nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }
}
