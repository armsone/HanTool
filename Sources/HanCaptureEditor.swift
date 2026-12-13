import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Annotation Models

enum CaptureAnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case crop
    case arrow
    case box
    case measure
    case pen
    case text

    var id: String { rawValue }

    var title: String {
        switch self {
        case .crop: return "자르기"
        case .arrow: return "화살표"
        case .box: return "사각형"
        case .measure: return "픽셀 측정"
        case .pen: return "펜"
        case .text: return "텍스트"
        }
    }

    var systemImage: String {
        switch self {
        case .crop: return "crop"
        case .arrow: return "arrow.up.right"
        case .box: return "rectangle"
        case .measure: return "ruler"
        case .pen: return "pencil.tip"
        case .text: return "textformat"
        }
    }
}

enum HanCapturePixelGeometry {
    static func pixelRect(
        from start: CGPoint,
        to end: CGPoint,
        pixelSize: CGSize
    ) -> (x: Int, y: Int, width: Int, height: Int)? {
        let totalW = Int(pixelSize.width.rounded())
        let totalH = Int(pixelSize.height.rounded())
        guard totalW > 0, totalH > 0 else { return nil }
        let minNX = min(max(min(start.x, end.x), 0), 1)
        let maxNX = min(max(max(start.x, end.x), 0), 1)
        let minNY = min(max(min(start.y, end.y), 0), 1)
        let maxNY = min(max(max(start.y, end.y), 0), 1)
        let x1 = max(0, min(totalW, Int((minNX * CGFloat(totalW)).rounded())))
        let y1 = max(0, min(totalH, Int((minNY * CGFloat(totalH)).rounded())))
        let x2 = max(0, min(totalW, Int((maxNX * CGFloat(totalW)).rounded())))
        let y2 = max(0, min(totalH, Int((maxNY * CGFloat(totalH)).rounded())))
        return (x1, y1, max(0, x2 - x1), max(0, y2 - y1))
    }

    static func labelText(x: Int, y: Int, width: Int, height: Int) -> String {
        "\(width) × \(height) px  (\(x), \(y))"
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
    let cropRectInOriginal: CGRect

    init(
        sourceLabel: String,
        pixelSize: CGSize,
        pointSize: CGSize,
        backingScale: CGFloat,
        capturedAt: Date,
        cropRectInOriginal: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    ) {
        self.sourceLabel = sourceLabel
        self.pixelSize = pixelSize
        self.pointSize = pointSize
        self.backingScale = backingScale
        self.capturedAt = capturedAt
        self.cropRectInOriginal = cropRectInOriginal
    }
}

// MARK: - Zoom Geometry

struct CaptureZoomCommand: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case fit
        case actualPixels
        case stepIn
        case stepOut
    }

    let id: Int
    let action: Action
}

enum HanCaptureZoomMath {
    static let canvasPadding: CGFloat = 16.0
    static let minManualZoom: CGFloat = 0.10
    static let maxZoom: CGFloat = 16.0
    static let zoomSteps: [CGFloat] = [
        0.10, 0.15, 0.25, 0.33, 0.50, 0.67, 0.75,
        1.00, 1.25, 1.50, 2.00, 3.00, 4.00, 6.00, 8.00, 12.00, 16.00
    ]

    static func imagePixelSize(for image: NSImage, metadata: CaptureImageMetadata?) -> CGSize {
        if let pixelSize = metadata?.pixelSize, pixelSize.width > 0, pixelSize.height > 0 {
            return pixelSize
        }
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), cg.width > 0, cg.height > 0 {
            return CGSize(width: cg.width, height: cg.height)
        }
        let scale = max(1.0, metadata?.backingScale ?? 1.0)
        return CGSize(width: image.size.width * scale, height: image.size.height * scale)
    }

    /// Returns point size where 100% zoom (1.0) equals 1 image pixel per display backing pixel.
    static func actualPointSize(pixelSize: CGSize, backingScale: CGFloat) -> CGSize {
        let safeScale = max(1.0, backingScale)
        return CGSize(
            width: max(1.0, pixelSize.width / safeScale),
            height: max(1.0, pixelSize.height / safeScale)
        )
    }

    static func displayedPointSize(pixelSize: CGSize, backingScale: CGFloat, zoomScale: CGFloat) -> CGSize {
        let actual = actualPointSize(pixelSize: pixelSize, backingScale: backingScale)
        return CGSize(
            width: actual.width * zoomScale,
            height: actual.height * zoomScale
        )
    }

    static func fitZoomScale(pixelSize: CGSize, backingScale: CGFloat, viewportSize: CGSize) -> CGFloat {
        let actual = actualPointSize(pixelSize: pixelSize, backingScale: backingScale)
        guard actual.width > 0, actual.height > 0, viewportSize.width > 0, viewportSize.height > 0 else {
            return 1.0
        }
        let availableW = max(1.0, viewportSize.width - canvasPadding * 2.0)
        let availableH = max(1.0, viewportSize.height - canvasPadding * 2.0)
        let rawFit = min(availableW / actual.width, availableH / actual.height)
        return min(maxZoom, max(0.02, rawFit))
    }

    static func minimumZoomScale(fitZoom: CGFloat) -> CGFloat {
        min(minManualZoom, max(0.02, fitZoom))
    }

    static func clampZoom(_ zoom: CGFloat, fitZoom: CGFloat) -> CGFloat {
        min(maxZoom, max(minimumZoomScale(fitZoom: fitZoom), zoom))
    }

    static func nextZoomIn(from current: CGFloat, fitZoom: CGFloat) -> CGFloat {
        let minZ = minimumZoomScale(fitZoom: fitZoom)
        let threshold = current * 1.02
        if let step = zoomSteps.first(where: { $0 > threshold && $0 >= minZ }) {
            return min(maxZoom, step)
        }
        return min(maxZoom, max(minZ, current * 1.25))
    }

    static func nextZoomOut(from current: CGFloat, fitZoom: CGFloat) -> CGFloat {
        let minZ = minimumZoomScale(fitZoom: fitZoom)
        let threshold = current / 1.02
        if let step = zoomSteps.last(where: { $0 < threshold && $0 >= minZ }) {
            return max(minZ, step)
        }
        return max(minZ, current / 1.25)
    }

    static func documentSize(
        pixelSize: CGSize,
        backingScale: CGFloat,
        zoomScale: CGFloat,
        viewportSize: CGSize
    ) -> CGSize {
        let displayed = displayedPointSize(pixelSize: pixelSize, backingScale: backingScale, zoomScale: zoomScale)
        return CGSize(
            width: max(viewportSize.width, ceil(displayed.width + canvasPadding * 2.0)),
            height: max(viewportSize.height, ceil(displayed.height + canvasPadding * 2.0))
        )
    }

    static func imageRect(
        in boundsSize: CGSize,
        pixelSize: CGSize,
        backingScale: CGFloat,
        zoomScale: CGFloat
    ) -> CGRect {
        let displayed = displayedPointSize(pixelSize: pixelSize, backingScale: backingScale, zoomScale: zoomScale)
        return CGRect(
            x: (boundsSize.width - displayed.width) * 0.5,
            y: (boundsSize.height - displayed.height) * 0.5,
            width: displayed.width,
            height: displayed.height
        )
    }
}

// MARK: - Editor State

@MainActor
final class CaptureEditorState: ObservableObject {
    private struct EditorSnapshot {
        let baseImage: NSImage
        let metadata: CaptureImageMetadata
        let annotations: [CaptureAnnotationItem]
    }

    @Published var sourceURL: URL?
    @Published var baseImage: NSImage?
    @Published var metadata: CaptureImageMetadata?

    @Published var selectedTool: CaptureAnnotationTool = .crop
    @Published var isEditingEnabled: Bool = false
    @Published var selectedColor: CaptureColorPreset = CaptureColorPreset.presets[0]
    @Published var strokeWidth: CGFloat = 4.0
    @Published var fontSize: CGFloat = 24.0

    @Published var annotations: [CaptureAnnotationItem] = []
    @Published var activeDraft: CaptureAnnotationItem?

    @Published var pendingTextNormalizedPoint: CGPoint?
    @Published var pendingTextDraft: String = ""
    @Published var pendingCropRect: CGRect?

    @Published var liveMeasurementText: String?
    @Published var statusMessage: String?
    @Published var errorMessage: String?

    @Published private(set) var hasSavedToFile: Bool = false
    @Published private(set) var hasUnsavedAnnotationChanges: Bool = false
    @Published private(set) var isCopiedSinceLastEdit: Bool = false

    @Published private(set) var zoomScale: CGFloat = 1.0
    @Published private(set) var minZoomScale: CGFloat = HanCaptureZoomMath.minManualZoom
    @Published private(set) var isFitToWindow: Bool = true
    @Published private(set) var sessionRevision: Int = 0
    @Published private(set) var imageGeometryRevision: Int = 0
    @Published private(set) var pendingZoomCommand: CaptureZoomCommand?

    private var nextZoomCommandID: Int = 0
    private(set) var originalBaseImage: NSImage?
    private(set) var originalMetadata: CaptureImageMetadata?
    private(set) var canonicalOriginalPNGData: Data?
    private(set) var openedHistoryItemID: UUID?
    private var undoStack: [EditorSnapshot] = []
    private let clipboardStore: ClipboardHistoryStore

    init(clipboardStore: ClipboardHistoryStore? = nil) {
        self.clipboardStore = clipboardStore ?? .shared
    }

    var canUndo: Bool {
        !undoStack.isEmpty
    }

    var zoomPercentage: Int {
        max(1, Int((zoomScale * 100.0).rounded()))
    }

    var isActualPixelsZoom: Bool {
        !isFitToWindow && abs(zoomScale - 1.0) < 0.005
    }

    func requestZoom(_ action: CaptureZoomCommand.Action) {
        guard baseImage != nil else { return }
        nextZoomCommandID &+= 1
        pendingZoomCommand = CaptureZoomCommand(id: nextZoomCommandID, action: action)
    }

    func syncViewZoomState(zoomScale: CGFloat, minZoomScale: CGFloat, isFitToWindow: Bool) {
        self.zoomScale = zoomScale
        self.minZoomScale = minZoomScale
        self.isFitToWindow = isFitToWindow
    }

    var isEditedSinceLoad: Bool {
        isCropped || !annotations.isEmpty
    }

    var isCropped: Bool {
        guard let meta = metadata, let orig = originalMetadata else { return false }
        return Int(meta.pixelSize.width.rounded()) != Int(orig.pixelSize.width.rounded()) ||
               Int(meta.pixelSize.height.rounded()) != Int(orig.pixelSize.height.rounded()) ||
               meta.cropRectInOriginal != CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    var hasUnsavedWork: Bool {
        guard baseImage != nil else { return false }
        return !hasSavedToFile || hasUnsavedAnnotationChanges || pendingTextNormalizedPoint != nil || pendingCropRect != nil
    }

    func loadCapture(url: URL, image: NSImage, sourceLabel: String, backingScale: CGFloat) {
        let rawPNG: Data? = (try? Data(contentsOf: url)).flatMap {
            !$0.isEmpty && ClipboardHistoryStore.isPNGData($0) ? $0 : nil
        }
        resetEditorSession(
            url: url,
            image: image,
            sourceLabel: sourceLabel,
            backingScale: backingScale,
            capturedAt: Date(),
            canonicalPNGData: rawPNG,
            historyItemID: nil,
            statusMessage: "캡처 완료 — 바로 자르기·주석을 추가하거나 복사·저장할 수 있습니다."
        )
    }

    func loadHistoryImage(url: URL, image: NSImage, pngData: Data?, item: ClipboardItem, backingScale: CGFloat) {
        let sourceLabel: String
        if let appName = item.sourceAppName, !appName.isEmpty {
            sourceLabel = "클립보드 기록 · \(appName)"
        } else {
            sourceLabel = "클립보드 기록"
        }
        let validPNG = pngData.flatMap { !$0.isEmpty && ClipboardHistoryStore.isPNGData($0) ? $0 : nil }
        resetEditorSession(
            url: url,
            image: image,
            sourceLabel: sourceLabel,
            backingScale: backingScale,
            capturedAt: item.copiedAt,
            canonicalPNGData: validPNG,
            historyItemID: item.id,
            statusMessage: "클립보드 기록에서 열었습니다 — 바로 자르기·주석을 추가하거나 복사·저장할 수 있습니다."
        )
    }

    private func resetEditorSession(
        url: URL,
        image: NSImage,
        sourceLabel: String,
        backingScale: CGFloat,
        capturedAt: Date,
        canonicalPNGData: Data?,
        historyItemID: UUID?,
        statusMessage: String
    ) {
        let cgSize: CGSize
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            cgSize = CGSize(width: cg.width, height: cg.height)
        } else {
            cgSize = image.size
        }

        let effectiveScale = image.size.width > 0
            ? max(1.0, cgSize.width / image.size.width)
            : max(1.0, backingScale)
        let meta = CaptureImageMetadata(
            sourceLabel: sourceLabel,
            pixelSize: cgSize,
            pointSize: image.size,
            backingScale: effectiveScale,
            capturedAt: capturedAt
        )

        self.selectedTool = .crop
        self.sourceURL = url
        self.originalBaseImage = image
        self.originalMetadata = meta
        self.canonicalOriginalPNGData = canonicalPNGData
        self.openedHistoryItemID = historyItemID
        self.baseImage = image
        self.metadata = meta
        self.annotations = []
        self.undoStack = []
        self.activeDraft = nil
        self.pendingTextNormalizedPoint = nil
        self.pendingTextDraft = ""
        self.pendingCropRect = nil
        self.liveMeasurementText = nil
        self.hasSavedToFile = false
        self.hasUnsavedAnnotationChanges = false
        self.isCopiedSinceLastEdit = false
        self.zoomScale = 1.0
        self.minZoomScale = HanCaptureZoomMath.minManualZoom
        self.isFitToWindow = true
        self.pendingZoomCommand = nil
        self.sessionRevision &+= 1
        self.imageGeometryRevision &+= 1
        self.errorMessage = nil
        self.statusMessage = statusMessage
    }

    @discardableResult
    func copyOriginalPixelsToClipboard(image: NSImage, pngURL: URL?) -> Bool {
        let pngData: Data?
        if let canonical = canonicalOriginalPNGData, !canonical.isEmpty {
            pngData = canonical
        } else if let pngURL, let fileData = try? Data(contentsOf: pngURL), !fileData.isEmpty {
            pngData = fileData
            canonicalOriginalPNGData = ClipboardHistoryStore.isPNGData(fileData) ? fileData : nil
        } else {
            let encoded = renderedPNGData()
            pngData = encoded
            canonicalOriginalPNGData = encoded
        }

        let copied = clipboardStore.exportAndRecordImage(
            image,
            pngData: pngData,
            recordInHistory: true
        )

        if copied {
            isCopiedSinceLastEdit = true
            errorMessage = nil
            statusMessage = "캡처 완료 — 원본 이미지를 클립보드에 즉시 복사했습니다."
        } else {
            errorMessage = "클립보드 복사에 실패했습니다. 편집 내용은 유지됩니다."
        }
        return copied
    }

    func clearCapture() {
        self.sourceURL = nil
        self.originalBaseImage = nil
        self.originalMetadata = nil
        self.canonicalOriginalPNGData = nil
        self.openedHistoryItemID = nil
        self.baseImage = nil
        self.metadata = nil
        self.annotations = []
        self.undoStack = []
        self.activeDraft = nil
        self.pendingTextNormalizedPoint = nil
        self.pendingTextDraft = ""
        self.pendingCropRect = nil
        self.liveMeasurementText = nil
        self.hasSavedToFile = false
        self.hasUnsavedAnnotationChanges = false
        self.isCopiedSinceLastEdit = false
        self.zoomScale = 1.0
        self.minZoomScale = HanCaptureZoomMath.minManualZoom
        self.isFitToWindow = true
        self.pendingZoomCommand = nil
        self.sessionRevision &+= 1
        self.imageGeometryRevision &+= 1
        self.errorMessage = nil
        self.statusMessage = nil
    }

    private func pushUndoSnapshot() {
        guard let baseImage, let metadata else { return }
        undoStack.append(
            EditorSnapshot(
                baseImage: baseImage,
                metadata: metadata,
                annotations: annotations
            )
        )
    }

    func addAnnotation(_ item: CaptureAnnotationItem) {
        pushUndoSnapshot()
        annotations.append(item)
        hasUnsavedAnnotationChanges = true
        isCopiedSinceLastEdit = false
        errorMessage = nil
    }

    func applyCrop(normalizedStart: CGPoint, normalizedEnd: CGPoint) {
        guard let baseImage,
              let currentMeta = metadata,
              let cgSource = baseImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return
        }

        let pixelW = cgSource.width
        let pixelH = cgSource.height
        guard pixelW > 0, pixelH > 0,
              let rectPx = HanCapturePixelGeometry.pixelRect(
                from: normalizedStart,
                to: normalizedEnd,
                pixelSize: CGSize(width: pixelW, height: pixelH)
              ) else {
            return
        }

        guard rectPx.width >= 2, rectPx.height >= 2 else {
            statusMessage = "자르기 영역이 너무 작습니다 (최소 2×2px)."
            return
        }

        if rectPx.x == 0 && rectPx.y == 0 && rectPx.width == pixelW && rectPx.height == pixelH {
            return
        }

        let cropPixelCGRect = CGRect(x: rectPx.x, y: rectPx.y, width: rectPx.width, height: rectPx.height)
        guard let croppedCG = cgSource.cropping(to: cropPixelCGRect) else {
            errorMessage = "선택한 영역을 자를 수 없습니다."
            return
        }

        let scale = baseImage.size.width > 0
            ? CGFloat(pixelW) / baseImage.size.width
            : currentMeta.backingScale
        let newPointSize = CGSize(
            width: CGFloat(rectPx.width) / max(1.0, scale),
            height: CGFloat(rectPx.height) / max(1.0, scale)
        )
        let croppedImage = NSImage(cgImage: croppedCG, size: newPointSize)

        let normCrop = CGRect(
            x: CGFloat(rectPx.x) / CGFloat(pixelW),
            y: CGFloat(rectPx.y) / CGFloat(pixelH),
            width: CGFloat(rectPx.width) / CGFloat(pixelW),
            height: CGFloat(rectPx.height) / CGFloat(pixelH)
        )

        let remappedAnnotations = remapAnnotations(annotations, intoCrop: normCrop)
        let prevOrig = currentMeta.cropRectInOriginal
        let nextOrig = CGRect(
            x: prevOrig.minX + normCrop.minX * prevOrig.width,
            y: prevOrig.minY + normCrop.minY * prevOrig.height,
            width: normCrop.width * prevOrig.width,
            height: normCrop.height * prevOrig.height
        )

        pushUndoSnapshot()
        self.baseImage = croppedImage
        self.metadata = CaptureImageMetadata(
            sourceLabel: currentMeta.sourceLabel,
            pixelSize: CGSize(width: rectPx.width, height: rectPx.height),
            pointSize: newPointSize,
            backingScale: max(1.0, scale),
            capturedAt: currentMeta.capturedAt,
            cropRectInOriginal: nextOrig
        )
        self.annotations = remappedAnnotations
        self.pendingTextNormalizedPoint = nil
        self.pendingTextDraft = ""
        self.liveMeasurementText = nil
        self.hasUnsavedAnnotationChanges = true
        self.isCopiedSinceLastEdit = false
        self.imageGeometryRevision &+= 1
        self.errorMessage = nil
        self.statusMessage = "자르기 완료: \(rectPx.width) × \(rectPx.height) px (원점 \(rectPx.x), \(rectPx.y))"
    }

    func restoreOriginalImage() {
        guard isCropped,
              let origImg = originalBaseImage,
              let origMeta = originalMetadata,
              let curMeta = metadata else {
            return
        }

        pushUndoSnapshot()
        let curCrop = curMeta.cropRectInOriginal
        let restoredAnnotations = annotations.map { item -> CaptureAnnotationItem in
            func toOriginal(_ p: CGPoint) -> CGPoint {
                CGPoint(
                    x: curCrop.minX + p.x * curCrop.width,
                    y: curCrop.minY + p.y * curCrop.height
                )
            }
            var copy = item
            copy.startPoint = toOriginal(item.startPoint)
            copy.endPoint = toOriginal(item.endPoint)
            copy.points = item.points.map(toOriginal)
            return copy
        }

        self.baseImage = origImg
        self.metadata = origMeta
        self.annotations = restoredAnnotations
        self.pendingCropRect = nil
        self.liveMeasurementText = nil
        self.hasUnsavedAnnotationChanges = true
        self.isCopiedSinceLastEdit = false
        self.imageGeometryRevision &+= 1
        self.errorMessage = nil
        self.statusMessage = "원본 크기(\(Int(origMeta.pixelSize.width))×\(Int(origMeta.pixelSize.height))px)로 복원했습니다."
    }

    func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        self.baseImage = snapshot.baseImage
        self.metadata = snapshot.metadata
        self.annotations = snapshot.annotations
        self.activeDraft = nil
        self.pendingTextNormalizedPoint = nil
        self.pendingTextDraft = ""
        self.pendingCropRect = nil
        self.liveMeasurementText = nil
        self.hasUnsavedAnnotationChanges = !undoStack.isEmpty
        self.isCopiedSinceLastEdit = false
        self.imageGeometryRevision &+= 1
        self.errorMessage = nil
        self.statusMessage = "이전 작업으로 되돌렸습니다."
    }

    func clearAll() {
        guard !annotations.isEmpty else { return }
        pushUndoSnapshot()
        annotations.removeAll()
        hasUnsavedAnnotationChanges = true
        isCopiedSinceLastEdit = false
        errorMessage = nil
        statusMessage = "모든 주석을 지웠습니다."
    }

    private func remapAnnotations(_ items: [CaptureAnnotationItem], intoCrop crop: CGRect) -> [CaptureAnnotationItem] {
        guard crop.width > 0, crop.height > 0 else { return [] }
        let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)

        func remap(_ p: CGPoint) -> CGPoint {
            CGPoint(
                x: (p.x - crop.minX) / crop.width,
                y: (p.y - crop.minY) / crop.height
            )
        }

        return items.compactMap { item in
            var copy = item
            copy.startPoint = remap(item.startPoint)
            copy.endPoint = remap(item.endPoint)
            copy.points = item.points.map(remap)

            let bounds: CGRect
            switch item.tool {
            case .pen:
                guard let first = copy.points.first else { return nil }
                var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
                for pt in copy.points.dropFirst() {
                    minX = min(minX, pt.x)
                    maxX = max(maxX, pt.x)
                    minY = min(minY, pt.y)
                    maxY = max(maxY, pt.y)
                }
                bounds = CGRect(x: minX, y: minY, width: max(0.001, maxX - minX), height: max(0.001, maxY - minY))
            case .text:
                bounds = CGRect(x: copy.startPoint.x - 0.05, y: copy.startPoint.y - 0.05, width: 0.25, height: 0.12)
            case .box, .measure, .arrow, .crop:
                bounds = CGRect(
                    x: min(copy.startPoint.x, copy.endPoint.x),
                    y: min(copy.startPoint.y, copy.endPoint.y),
                    width: max(0.001, abs(copy.endPoint.x - copy.startPoint.x)),
                    height: max(0.001, abs(copy.endPoint.y - copy.startPoint.y))
                )
            }

            return bounds.intersects(unitRect) ? copy : nil
        }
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

    func cancelPendingCrop() {
        pendingCropRect = nil
        liveMeasurementText = nil
    }

    func commitPendingCrop() {
        guard let rect = pendingCropRect else { return }
        pendingCropRect = nil
        applyCrop(
            normalizedStart: CGPoint(x: rect.minX, y: rect.minY),
            normalizedEnd: CGPoint(x: rect.maxX, y: rect.maxY)
        )
    }

    @discardableResult
    func copyToClipboard() -> Bool {
        let imageToCopy: NSImage?
        let pngData: Data?
        let shouldRecordInHistory: Bool

        if !isEditedSinceLoad, let baseImage {
            imageToCopy = baseImage
            if let canonical = canonicalOriginalPNGData, !canonical.isEmpty {
                pngData = canonical
            } else {
                let encoded = renderedPNGData()
                canonicalOriginalPNGData = encoded
                pngData = encoded
            }
            shouldRecordInHistory = (openedHistoryItemID == nil)
        } else {
            imageToCopy = renderedImage()
            pngData = renderedPNGData()
            shouldRecordInHistory = true
        }

        guard let imageToCopy else {
            errorMessage = "복사할 이미지가 없습니다. 현재 편집 내용은 그대로 유지됩니다."
            return false
        }

        let copied = clipboardStore.exportAndRecordImage(
            imageToCopy,
            pngData: pngData,
            recordInHistory: shouldRecordInHistory
        )
        if copied {
            isCopiedSinceLastEdit = true
            errorMessage = nil
            statusMessage = "현재 이미지를 클립보드에 복사했습니다."
            return true
        }
        errorMessage = "클립보드 복사에 실패했습니다. 편집 내용은 유지됩니다."
        return false
    }

    private func exportPNGData() -> Data? {
        let exportPNG: Data?
        if !isEditedSinceLoad, let canonical = canonicalOriginalPNGData, !canonical.isEmpty {
            exportPNG = canonical
        } else {
            exportPNG = renderedPNGData()
        }
        return exportPNG
    }

    func makeDragFile() -> (URL, Data)? {
        guard let pngData = exportPNGData() else {
            errorMessage = "드래그할 이미지를 만들 수 없습니다."
            return nil
        }

        let tempDir = FileManager.default.temporaryDirectory
        let uuid = UUID().uuidString
        let subdirName = "HanTool-drag-\(uuid)"
        let subdirURL = tempDir.appendingPathComponent(subdirName)

        do {
            try FileManager.default.createDirectory(at: subdirURL, withIntermediateDirectories: false, attributes: [FileAttributeKey.posixPermissions: 0o700])

        } catch {
            errorMessage = "드래그할 파일을 준비하지 못했습니다."
            return nil
        }
        do {
            let fileName = Self.defaultFileName()
            let fileURL = subdirURL.appendingPathComponent(fileName)

            try pngData.write(to: fileURL)
            return (fileURL, pngData)
        } catch {
            errorMessage = "드래그할 PNG 파일을 쓰지 못했습니다."
            try? FileManager.default.removeItem(at: subdirURL)
            return nil
        }
    }

    func saveWithPanel() {
        guard let pngData = exportPNGData() else {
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
        pixelToPointScale: CGFloat,
        imagePixelSize: CGSize = .zero
    ) {
        for item in items {
            drawAnnotation(item, in: imageRect, scaleFactor: pixelToPointScale, imagePixelSize: imagePixelSize)
        }
    }

    static func drawAnnotation(
        _ item: CaptureAnnotationItem,
        in rect: CGRect,
        scaleFactor: CGFloat,
        imagePixelSize: CGSize = .zero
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
        case .crop:
            // Crop preview is rendered interactively by the canvas overlay.
            return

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
            guard boxRect.width >= 1 && boxRect.height >= 1 else { return }
            let path = NSBezierPath(roundedRect: boxRect, xRadius: 4.0 * scaleFactor, yRadius: 4.0 * scaleFactor)
            path.lineWidth = lineWidth
            color.setStroke()
            path.stroke()

        case .measure:
            let p1 = denormalize(item.startPoint)
            let p2 = denormalize(item.endPoint)
            let boxRect = CGRect(
                x: min(p1.x, p2.x),
                y: min(p1.y, p2.y),
                width: abs(p2.x - p1.x),
                height: abs(p2.y - p1.y)
            )
            guard boxRect.width >= 1 && boxRect.height >= 1 else { return }

            color.withAlphaComponent(0.10).setFill()
            NSBezierPath(rect: boxRect).fill()

            let path = NSBezierPath(rect: boxRect)
            path.lineWidth = max(1.5, min(lineWidth, 2.5 * scaleFactor))
            let dash: [CGFloat] = [5.0 * scaleFactor, 3.5 * scaleFactor]
            path.setLineDash(dash, count: 2, phase: 0)
            color.setStroke()
            path.stroke()

            let pixelSource = (imagePixelSize.width > 0 && imagePixelSize.height > 0)
                ? imagePixelSize
                : rect.size
            if let px = HanCapturePixelGeometry.pixelRect(
                from: item.startPoint,
                to: item.endPoint,
                pixelSize: pixelSource
            ), px.width > 0, px.height > 0 {
                let text = HanCapturePixelGeometry.labelText(x: px.x, y: px.y, width: px.width, height: px.height)
                drawMeasurementBadge(
                    text: text,
                    near: boxRect,
                    within: rect,
                    accentColor: color,
                    scaleFactor: scaleFactor
                )
            }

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

    static func drawMeasurementBadge(
        text: String,
        near boxRect: CGRect,
        within boundsRect: CGRect,
        accentColor: NSColor,
        scaleFactor: CGFloat
    ) {
        let fontSize = max(11.0, 12.0 * scaleFactor)
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let nsText = text as NSString
        let textSize = nsText.size(withAttributes: attrs)
        let padX = 7.0 * scaleFactor
        let padY = 3.5 * scaleFactor
        let badgeW = textSize.width + padX * 2
        let badgeH = textSize.height + padY * 2
        let gap = 5.0 * scaleFactor

        let minXBound = boundsRect.minX + 2
        let maxXBound = max(minXBound, boundsRect.maxX - badgeW - 2)
        let badgeX = min(max(boxRect.minX, minXBound), maxXBound)

        let aboveY = boxRect.minY - badgeH - gap
        let insideY = boxRect.minY + gap
        let belowY = boxRect.maxY + gap
        let badgeY: CGFloat
        if aboveY >= boundsRect.minY + 2 {
            badgeY = aboveY
        } else if insideY + badgeH <= boundsRect.maxY - 2 {
            badgeY = insideY
        } else {
            badgeY = min(belowY, max(boundsRect.minY + 2, boundsRect.maxY - badgeH - 2))
        }

        let badgeRect = CGRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)
        NSColor.black.withAlphaComponent(0.82).setFill()
        let pill = NSBezierPath(roundedRect: badgeRect, xRadius: 5.0 * scaleFactor, yRadius: 5.0 * scaleFactor)
        pill.fill()
        accentColor.withAlphaComponent(0.9).setStroke()
        pill.lineWidth = max(1.0, 1.0 * scaleFactor)
        pill.stroke()

        nsText.draw(at: CGPoint(x: badgeRect.minX + padX, y: badgeRect.minY + padY), withAttributes: attrs)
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

        let fallbackSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let preferredSpace = cgSource.colorSpace ?? fallbackSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredSpace,
            bitmapInfo: bitmapInfo
        ) ?? CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: fallbackSpace,
            bitmapInfo: bitmapInfo
        )
        guard let ctx else { return nil }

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

        drawAnnotations(
            annotations,
            in: fullPixelRect,
            pixelToPointScale: effectiveScale,
            imagePixelSize: CGSize(width: pixelWidth, height: pixelHeight)
        )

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

@MainActor
enum HanCaptureEditorPanIntent {
    static func isSpacePanEvent(_ event: CGEvent) -> Bool {
        guard event.getIntegerValueField(.keyboardEventKeycode) == 49 else {
            return false
        }
        let blockingFlags: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        guard event.flags.intersection(blockingFlags).isEmpty else {
            return false
        }
        guard NSApp.isActive,
              let keyWindow = NSApp.keyWindow as? HanCaptureStudioWindow,
              keyWindow.level == .normal,
              keyWindow.attachedSheet == nil,
              !(keyWindow.firstResponder is NSText),
              let contentView = keyWindow.contentView else {
            return false
        }
        return hasActivePannableCanvas(in: contentView)
    }

    private static func hasActivePannableCanvas(in view: NSView) -> Bool {
        if let canvas = view as? HanCaptureCanvasNSView {
            return !canvas.isHiddenOrHasHiddenAncestor
                && !canvas.visibleRect.isEmpty
                && !canvas.isTextInputActive
                && canvas.canPanImage
        }
        for subview in view.subviews {
            if hasActivePannableCanvas(in: subview) {
                return true
            }
        }
        return false
    }
}

final class HanCaptureCanvasNSView: NSView {
    weak var state: CaptureEditorState?
    var zoomScale: CGFloat = 1.0
    var backingScale: CGFloat = 2.0

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private enum CropHandle {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left, interior
    }

    private var dragStartNormalized: CGPoint?
    private var penPointsNormalized: [CGPoint] = []
    private var activeCropHandle: CropHandle?
    private var cropDragStartNormalized: CGPoint?
    private var cropDragInitialRect: CGRect?
    private var isSpacePanReady: Bool = false
    private var isPanning: Bool = false
    private var panStartWindowPoint: CGPoint = .zero
    private var panStartOrigin: CGPoint = .zero
    private var panTrackingArea: NSTrackingArea?
    private var windowResignObserver: NSObjectProtocol?
    private var appResignObserver: NSObjectProtocol?
    private var keyMonitor: Any?

    deinit {
        removePanObservers()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        cancelSpacePan()
        removePanObservers()
        guard let window else { return }
        windowResignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.cancelSpacePan()
        }
        appResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            self?.cancelSpacePan()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalKeyEvent(event) ? nil : event
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let panTrackingArea {
            removeTrackingArea(panTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        panTrackingArea = area
    }

    override func resetCursorRects() {
        guard state?.baseImage != nil else { return }
        if isPanning {
            addCursorRect(bounds, cursor: .closedHand)
        } else if isSpacePanReady {
            addCursorRect(bounds, cursor: .openHand)
        } else {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }

    func currentImageRect() -> CGRect {
        guard let state, let baseImage = state.baseImage else {
            return .zero
        }
        let pixelSize = HanCaptureZoomMath.imagePixelSize(for: baseImage, metadata: state.metadata)
        let effectiveBacking = max(1.0, window?.backingScaleFactor ?? backingScale)
        return HanCaptureZoomMath.imageRect(
            in: bounds.size,
            pixelSize: pixelSize,
            backingScale: effectiveBacking,
            zoomScale: zoomScale
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        NSColor(calibratedWhite: 0.14, alpha: 1.0).setFill()
        bounds.fill()

        guard let state, let baseImage = state.baseImage else {
            return
        }

        let imageRect = currentImageRect()
        guard imageRect.width > 0, imageRect.height > 0 else {
            return
        }

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.set()
        NSColor.clear.setFill()
        NSBezierPath(rect: imageRect).fill()
        NSGraphicsContext.restoreGraphicsState()

        let interpolation: NSImageInterpolation = zoomScale >= 2.0 ? .none : .high
        baseImage.draw(
            in: imageRect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: [.interpolation: interpolation]
        )

        let displayScale = baseImage.size.width > 0 ? (imageRect.width / baseImage.size.width) : 1.0
        let pixelSize = HanCaptureZoomMath.imagePixelSize(for: baseImage, metadata: state.metadata)

        var allItems = state.annotations
        if let draft = state.activeDraft, draft.tool != .crop {
            allItems.append(draft)
        }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: imageRect).addClip()
        HanCaptureAnnotationRenderer.drawAnnotations(
            allItems,
            in: imageRect,
            pixelToPointScale: displayScale,
            imagePixelSize: pixelSize
        )

        if let draft = state.activeDraft {
            let p1 = CGPoint(
                x: imageRect.minX + draft.startPoint.x * imageRect.width,
                y: imageRect.minY + draft.startPoint.y * imageRect.height
            )
            let p2 = CGPoint(
                x: imageRect.minX + draft.endPoint.x * imageRect.width,
                y: imageRect.minY + draft.endPoint.y * imageRect.height
            )
            let boxRect = CGRect(
                x: min(p1.x, p2.x),
                y: min(p1.y, p2.y),
                width: abs(p2.x - p1.x),
                height: abs(p2.y - p1.y)
            )

            if draft.tool == .crop, boxRect.width >= 1, boxRect.height >= 1 {
                let dimPath = NSBezierPath(rect: imageRect)
                dimPath.appendRect(boxRect)
                dimPath.windingRule = .evenOdd
                NSColor.black.withAlphaComponent(0.48).setFill()
                dimPath.fill()

                NSColor.white.setStroke()
                let border = NSBezierPath(rect: boxRect)
                border.lineWidth = 1.5
                border.stroke()
            }

            if (draft.tool == .crop || draft.tool == .box),
               let px = HanCapturePixelGeometry.pixelRect(from: draft.startPoint, to: draft.endPoint, pixelSize: pixelSize),
               px.width > 0, px.height > 0 {
                let label = HanCapturePixelGeometry.labelText(x: px.x, y: px.y, width: px.width, height: px.height)
                HanCaptureAnnotationRenderer.drawMeasurementBadge(
                    text: label,
                    near: boxRect,
                    within: imageRect,
                    accentColor: draft.tool == .crop ? .white : draft.color.nsColor,
                    scaleFactor: min(2.0, max(0.85, displayScale))
                )
            }
        } else if state.selectedTool == .crop, let cropNorm = state.pendingCropRect {
            let boxRect = CGRect(
                x: imageRect.minX + cropNorm.minX * imageRect.width,
                y: imageRect.minY + cropNorm.minY * imageRect.height,
                width: cropNorm.width * imageRect.width,
                height: cropNorm.height * imageRect.height
            )
            if boxRect.width >= 1, boxRect.height >= 1 {
                let dimPath = NSBezierPath(rect: imageRect)
                dimPath.appendRect(boxRect)
                dimPath.windingRule = .evenOdd
                NSColor.black.withAlphaComponent(0.48).setFill()
                dimPath.fill()

                NSColor.white.setStroke()
                let border = NSBezierPath(rect: boxRect)
                border.lineWidth = 1.5
                border.stroke()

                drawCropHandles(around: boxRect)

                let startPt = CGPoint(x: cropNorm.minX, y: cropNorm.minY)
                let endPt = CGPoint(x: cropNorm.maxX, y: cropNorm.maxY)
                if let px = HanCapturePixelGeometry.pixelRect(from: startPt, to: endPt, pixelSize: pixelSize),
                   px.width > 0, px.height > 0 {
                    let label = HanCapturePixelGeometry.labelText(x: px.x, y: px.y, width: px.width, height: px.height)
                    HanCaptureAnnotationRenderer.drawMeasurementBadge(
                        text: label,
                        near: boxRect,
                        within: imageRect,
                        accentColor: .white,
                        scaleFactor: min(2.0, max(0.85, displayScale))
                    )
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    var canPanImage: Bool {
        guard state?.baseImage != nil,
              let scrollView = enclosingScrollView else {
            return false
        }
        let viewport = scrollView.contentView.bounds.size
        return frame.width > viewport.width + 0.5 || frame.height > viewport.height + 0.5
    }

    var isTextInputActive: Bool {
        if state?.pendingTextNormalizedPoint != nil {
            return true
        }
        if let responder = window?.firstResponder, responder is NSTextView || responder is NSText {
            return true
        }
        return false
    }

    private static let isPanTraceEnabled = ProcessInfo.processInfo.environment["HANTOOL_PAN_TRACE"] == "1"

    private func tracePan(_ message: String) {
        guard Self.isPanTraceEnabled else { return }
        if let data = "[pan-trace] \(message)\n".data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    func handleWindowPanEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            guard !isPanning,
                  state?.baseImage != nil,
                  !isTextInputActive,
                  canPanImage,
                  let scrollView = enclosingScrollView else {
                return false
            }
            let localPoint = convert(event.locationInWindow, from: nil)
            guard visibleRect.contains(localPoint) else {
                return false
            }
            let blockingModifiers = event.modifierFlags
                .intersection(.deviceIndependentFlagsMask)
                .intersection([.command, .control, .option])
            guard blockingModifiers.isEmpty else {
                return false
            }
            let physicalSpaceDown = CGEventSource.keyState(.combinedSessionState, key: 49)
            guard isSpacePanReady || physicalSpaceDown else {
                return false
            }
            isSpacePanReady = true
            isPanning = true
            panStartWindowPoint = event.locationInWindow
            panStartOrigin = scrollView.contentView.bounds.origin
            updatePanCursor()
            tracePan("down pt=(\(Int(panStartWindowPoint.x)),\(Int(panStartWindowPoint.y))) origin=(\(Int(panStartOrigin.x)),\(Int(panStartOrigin.y))) local=\(isSpacePanReady) phys=\(physicalSpaceDown)")
            return true

        case .leftMouseDragged:
            guard isPanning else { return false }
            applyPanDrag(with: event)
            return true

        case .leftMouseUp:
            guard isPanning else { return false }
            isPanning = false
            updatePanCursor()
            tracePan("up")
            return true

        default:
            return false
        }
    }

    private func applyPanDrag(with event: NSEvent) {
        guard let scrollView = enclosingScrollView else { return }
        let dx = event.locationInWindow.x - panStartWindowPoint.x
        let dy = event.locationInWindow.y - panStartWindowPoint.y
        let clipView = scrollView.contentView
        let rawOrigin = CGPoint(
            x: panStartOrigin.x - dx,
            y: panStartOrigin.y + dy
        )
        let constrainedOrigin = clipView.constrainBoundsRect(CGRect(origin: rawOrigin, size: clipView.bounds.size)).origin
        clipView.scroll(to: constrainedOrigin)
        scrollView.reflectScrolledClipView(clipView)
        tracePan("drag d=(\(Int(dx)),\(Int(dy))) origin=(\(Int(constrainedOrigin.x)),\(Int(constrainedOrigin.y)))")
    }

    private func removePanObservers() {
        if let windowResignObserver {
            NotificationCenter.default.removeObserver(windowResignObserver)
            self.windowResignObserver = nil
        }
        if let appResignObserver {
            NotificationCenter.default.removeObserver(appResignObserver)
            self.appResignObserver = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func updatePanCursor() {
        window?.invalidateCursorRects(for: self)
        guard state?.baseImage != nil else { return }
        if isPanning {
            NSCursor.closedHand.set()
        } else if isSpacePanReady {
            NSCursor.openHand.set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    private func handleLocalKeyEvent(_ event: NSEvent) -> Bool {
        guard event.keyCode == 49,
              let window else {
            return false
        }

        if event.type == .keyUp {
            guard isSpacePanReady || isPanning else { return false }
            guard event.window == nil || event.window == window else { return false }
            isSpacePanReady = false
            isPanning = false
            updatePanCursor()
            return true
        }

        guard event.type == .keyDown,
              window.isKeyWindow,
              (event.window == nil || event.window == window),
              !isHiddenOrHasHiddenAncestor,
              !visibleRect.isEmpty,
              let scrollView = enclosingScrollView,
              !scrollView.isHiddenOrHasHiddenAncestor else {
            return false
        }

        let blockingModifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option])
        guard blockingModifiers.isEmpty,
              !isTextInputActive,
              canPanImage else {
            return false
        }

        if !event.isARepeat, !isSpacePanReady {
            isSpacePanReady = true
            updatePanCursor()
        }
        return true
    }

    private func cancelSpacePan() {
        guard isSpacePanReady || isPanning else { return }
        isSpacePanReady = false
        isPanning = false
        updatePanCursor()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isSpacePanReady || isPanning {
            updatePanCursor()
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if !isPanning {
            window?.invalidateCursorRects(for: self)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            if event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty && window?.attachedSheet == nil && !isTextInputActive {
                if let state, state.pendingCropRect != nil {
                    state.commitPendingCrop()
                    needsDisplay = true
                    return
                }
            }
        }

        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            Task { @MainActor [weak self] in
                self?.state?.undo()
                self?.needsDisplay = true
            }
            return
        }

        let blockingModifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option])
        if event.keyCode == 49, blockingModifiers.isEmpty, !isTextInputActive, canPanImage {
            if event.isARepeat {
                return
            }
            if !isSpacePanReady {
                isSpacePanReady = true
                updatePanCursor()
            }
            return
        }

        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49, (isSpacePanReady || isPanning) {
            isSpacePanReady = false
            isPanning = false
            updatePanCursor()
            return
        }
        super.keyUp(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let state else { return }

        if isSpacePanReady, canPanImage, let scrollView = enclosingScrollView {
            isPanning = true
            panStartWindowPoint = event.locationInWindow
            panStartOrigin = scrollView.contentView.bounds.origin
            updatePanCursor()
            return
        }

        guard !CGEventSource.keyState(.combinedSessionState, key: 49) else { return }

        if state.selectedTool == .text {
            guard let norm = normalizedPoint(for: event, clamp: false) else { return }
            state.pendingTextNormalizedPoint = norm
            state.pendingTextDraft = ""
            needsDisplay = true
            return
        }

        if state.selectedTool == .crop, let pending = state.pendingCropRect {
            let localPoint = convert(event.locationInWindow, from: nil)
            let imageRect = currentImageRect()
            if let hit = cropHandle(at: localPoint, in: imageRect, cropNorm: pending),
               let startNorm = unclampedNormalizedPoint(for: event) {
                activeCropHandle = hit
                cropDragStartNormalized = startNorm
                cropDragInitialRect = pending
                updateCropLiveMeasurement(for: pending, state: state)
                needsDisplay = true
                return
            }
            state.pendingCropRect = nil
            state.liveMeasurementText = nil
        }

        guard let norm = normalizedPoint(for: event, clamp: true) else { return }

        dragStartNormalized = norm
        state.liveMeasurementText = nil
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
        if isPanning {
            applyPanDrag(with: event)
            return
        }

        _ = autoscroll(with: event)
        if let handle = activeCropHandle,
           let initial = cropDragInitialRect,
           let startNorm = cropDragStartNormalized,
           let state,
           let currentNorm = unclampedNormalizedPoint(for: event) {
            let dx = currentNorm.x - startNorm.x
            let dy = currentNorm.y - startNorm.y
            let updated: CGRect
            if handle == .interior {
                let clampedX = min(max(initial.minX + dx, 0.0), max(0.0, 1.0 - initial.width))
                let clampedY = min(max(initial.minY + dy, 0.0), max(0.0, 1.0 - initial.height))
                updated = CGRect(x: clampedX, y: clampedY, width: initial.width, height: initial.height)
            } else {
                let pixelSize = state.metadata?.pixelSize ?? state.baseImage?.size ?? CGSize(width: 100, height: 100)
                let minW = min(1.0, 2.0 / max(2.0, pixelSize.width))
                let minH = min(1.0, 2.0 / max(2.0, pixelSize.height))
                var minX = initial.minX
                var maxX = initial.maxX
                var minY = initial.minY
                var maxY = initial.maxY
                switch handle {
                case .topLeft:
                    minX = min(max(initial.minX + dx, 0.0), maxX - minW)
                    minY = min(max(initial.minY + dy, 0.0), maxY - minH)
                case .top:
                    minY = min(max(initial.minY + dy, 0.0), maxY - minH)
                case .topRight:
                    maxX = max(min(initial.maxX + dx, 1.0), minX + minW)
                    minY = min(max(initial.minY + dy, 0.0), maxY - minH)
                case .right:
                    maxX = max(min(initial.maxX + dx, 1.0), minX + minW)
                case .bottomRight:
                    maxX = max(min(initial.maxX + dx, 1.0), minX + minW)
                    maxY = max(min(initial.maxY + dy, 1.0), minY + minH)
                case .bottom:
                    maxY = max(min(initial.maxY + dy, 1.0), minY + minH)
                case .bottomLeft:
                    minX = min(max(initial.minX + dx, 0.0), maxX - minW)
                    maxY = max(min(initial.maxY + dy, 1.0), minY + minH)
                case .left:
                    minX = min(max(initial.minX + dx, 0.0), maxX - minW)
                case .interior:
                    break
                }
                updated = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
            state.pendingCropRect = updated
            updateCropLiveMeasurement(for: updated, state: state)
            needsDisplay = true
            return
        }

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
            state.liveMeasurementText = nil
        } else {
            state.activeDraft = CaptureAnnotationItem(
                tool: state.selectedTool,
                startPoint: start,
                endPoint: norm,
                color: state.selectedColor,
                lineWidthPoints: state.strokeWidth
            )
            if state.selectedTool == .crop || state.selectedTool == .box || state.selectedTool == .measure {
                let pixelSize = state.metadata?.pixelSize ?? state.baseImage?.size ?? .zero
                if let px = HanCapturePixelGeometry.pixelRect(from: start, to: norm, pixelSize: pixelSize) {
                    state.liveMeasurementText = HanCapturePixelGeometry.labelText(x: px.x, y: px.y, width: px.width, height: px.height)
                }
            } else {
                state.liveMeasurementText = nil
            }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if isPanning {
            isPanning = false
            updatePanCursor()
            return
        }

        if activeCropHandle != nil {
            activeCropHandle = nil
            cropDragStartNormalized = nil
            cropDragInitialRect = nil
            needsDisplay = true
            return
        }

        guard let state else { return }
        if let draft = state.activeDraft {
            let pixelSize = state.metadata?.pixelSize ?? state.baseImage?.size ?? .zero
            switch draft.tool {
            case .crop:
                if let px = HanCapturePixelGeometry.pixelRect(from: draft.startPoint, to: draft.endPoint, pixelSize: pixelSize),
                   px.width >= 2, px.height >= 2 {
                    let normRect = CGRect(
                        x: min(draft.startPoint.x, draft.endPoint.x),
                        y: min(draft.startPoint.y, draft.endPoint.y),
                        width: abs(draft.endPoint.x - draft.startPoint.x),
                        height: abs(draft.endPoint.y - draft.startPoint.y)
                    )
                    state.pendingCropRect = normRect
                    state.liveMeasurementText = HanCapturePixelGeometry.labelText(x: px.x, y: px.y, width: px.width, height: px.height)
                } else {
                    state.pendingCropRect = nil
                    state.liveMeasurementText = nil
                }
            case .pen:
                if draft.points.count >= 2 {
                    state.addAnnotation(draft)
                }
            case .box, .measure:
                if let px = HanCapturePixelGeometry.pixelRect(from: draft.startPoint, to: draft.endPoint, pixelSize: pixelSize),
                   px.width >= 2, px.height >= 2 {
                    state.addAnnotation(draft)
                }
            case .arrow:
                let dxPx = (draft.endPoint.x - draft.startPoint.x) * max(1, pixelSize.width)
                let dyPx = (draft.endPoint.y - draft.startPoint.y) * max(1, pixelSize.height)
                if hypot(dxPx, dyPx) >= 4 {
                    state.addAnnotation(draft)
                }
            case .text:
                break
            }
        }
        state.activeDraft = nil
        if state.pendingCropRect == nil {
            state.liveMeasurementText = nil
        }
        dragStartNormalized = nil
        penPointsNormalized = []
        needsDisplay = true
    }

    private func updateCropLiveMeasurement(for cropNorm: CGRect, state: CaptureEditorState) {
        let pixelSize = state.metadata?.pixelSize ?? state.baseImage?.size ?? .zero
        let startPt = CGPoint(x: cropNorm.minX, y: cropNorm.minY)
        let endPt = CGPoint(x: cropNorm.maxX, y: cropNorm.maxY)
        if let px = HanCapturePixelGeometry.pixelRect(from: startPt, to: endPt, pixelSize: pixelSize) {
            state.liveMeasurementText = HanCapturePixelGeometry.labelText(x: px.x, y: px.y, width: px.width, height: px.height)
        }
    }

    private func drawCropHandles(around boxRect: CGRect) {
        let handleSize: CGFloat = 8.0
        let half = handleSize * 0.5
        let points: [CGPoint] = [
            CGPoint(x: boxRect.minX, y: boxRect.minY),
            CGPoint(x: boxRect.midX, y: boxRect.minY),
            CGPoint(x: boxRect.maxX, y: boxRect.minY),
            CGPoint(x: boxRect.maxX, y: boxRect.midY),
            CGPoint(x: boxRect.maxX, y: boxRect.maxY),
            CGPoint(x: boxRect.midX, y: boxRect.maxY),
            CGPoint(x: boxRect.minX, y: boxRect.maxY),
            CGPoint(x: boxRect.minX, y: boxRect.midY)
        ]
        for pt in points {
            let r = CGRect(x: pt.x - half, y: pt.y - half, width: handleSize, height: handleSize)
            NSColor.white.setFill()
            NSBezierPath(rect: r).fill()
            NSColor.black.withAlphaComponent(0.75).setStroke()
            let stroke = NSBezierPath(rect: r)
            stroke.lineWidth = 1.0
            stroke.stroke()
        }
    }

    private func cropHandle(at localPoint: CGPoint, in imageRect: CGRect, cropNorm: CGRect) -> CropHandle? {
        guard imageRect.width > 0, imageRect.height > 0 else { return nil }
        let boxRect = CGRect(
            x: imageRect.minX + cropNorm.minX * imageRect.width,
            y: imageRect.minY + cropNorm.minY * imageRect.height,
            width: cropNorm.width * imageRect.width,
            height: cropNorm.height * imageRect.height
        )
        let hitRadius: CGFloat = 8.0
        let handles: [(CropHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: boxRect.minX, y: boxRect.minY)),
            (.topRight, CGPoint(x: boxRect.maxX, y: boxRect.minY)),
            (.bottomRight, CGPoint(x: boxRect.maxX, y: boxRect.maxY)),
            (.bottomLeft, CGPoint(x: boxRect.minX, y: boxRect.maxY)),
            (.top, CGPoint(x: boxRect.midX, y: boxRect.minY)),
            (.right, CGPoint(x: boxRect.maxX, y: boxRect.midY)),
            (.bottom, CGPoint(x: boxRect.midX, y: boxRect.maxY)),
            (.left, CGPoint(x: boxRect.minX, y: boxRect.midY))
        ]
        for (handle, center) in handles {
            if abs(localPoint.x - center.x) <= hitRadius && abs(localPoint.y - center.y) <= hitRadius {
                return handle
            }
        }
        if boxRect.contains(localPoint) {
            return .interior
        }
        return nil
    }

    private func unclampedNormalizedPoint(for event: NSEvent) -> CGPoint? {
        guard state?.baseImage != nil else { return nil }
        let local = convert(event.locationInWindow, from: nil)
        let imageRect = currentImageRect()
        guard imageRect.width > 0, imageRect.height > 0 else { return nil }
        return CGPoint(
            x: (local.x - imageRect.minX) / imageRect.width,
            y: (local.y - imageRect.minY) / imageRect.height
        )
    }

    private func normalizedPoint(for event: NSEvent, clamp: Bool = false) -> CGPoint? {
        guard state?.baseImage != nil else { return nil }
        let local = convert(event.locationInWindow, from: nil)
        if clamp && !bounds.contains(local) {
            return nil
        }
        let imageRect = currentImageRect()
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

final class HanCaptureZoomScrollView: NSScrollView {
    weak var state: CaptureEditorState?
    let canvasView = HanCaptureCanvasNSView()

    private var isFitToWindow: Bool = true
    private var zoomScale: CGFloat = 1.0
    private var lastBackingScale: CGFloat = 0
    private var lastViewportSize: CGSize = .zero
    private var lastPixelSize: CGSize = .zero
    private var lastSessionRevision: Int = -1
    private var lastGeometryRevision: Int = -1
    private var lastHandledZoomCommandID: Int = -1
    private var lastReportedZoomScale: CGFloat = -1
    private var lastReportedMinZoomScale: CGFloat = -1
    private var lastReportedFitToWindow: Bool?
    private var needsCanvasFocus: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureScrollView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureScrollView()
    }

    private func configureScrollView() {
        let canvasBackground = NSColor(calibratedWhite: 0.14, alpha: 1.0)
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        borderType = .noBorder
        drawsBackground = true
        backgroundColor = canvasBackground
        allowsMagnification = false
        contentView.drawsBackground = true
        contentView.backgroundColor = canvasBackground
        documentView = canvasView
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        recalculateLayoutIfNeeded(preserveCenterAnchor: false)
        focusCanvasIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        recalculateLayoutIfNeeded(preserveCenterAnchor: true)
    }

    override func layout() {
        super.layout()
        recalculateLayoutIfNeeded(preserveCenterAnchor: true)
    }

    override func magnify(with event: NSEvent) {
        guard state?.baseImage != nil else {
            super.magnify(with: event)
            return
        }
        guard abs(event.magnification) > 0.0001 else {
            return
        }
        let factor = max(0.25, 1.0 + event.magnification)
        let pointerInClip = contentView.convert(event.locationInWindow, from: nil)
        let anchorInViewport = CGPoint(
            x: pointerInClip.x - contentView.bounds.origin.x,
            y: pointerInClip.y - contentView.bounds.origin.y
        )
        applyZoom(zoomScale * factor, isFit: false, anchorInViewport: anchorInViewport, resetScroll: false)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard state?.baseImage != nil else {
            return super.performKeyEquivalent(with: event)
        }
        let relevantFlags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        guard relevantFlags.contains(.command),
              relevantFlags.subtracting([.command, .shift]).isEmpty,
              let chars = event.charactersIgnoringModifiers else {
            return super.performKeyEquivalent(with: event)
        }

        switch chars {
        case "=", "+":
            performZoomAction(.stepIn)
            return true
        case "-" where relevantFlags == .command:
            performZoomAction(.stepOut)
            return true
        case "0" where relevantFlags == .command:
            performZoomAction(.fit)
            return true
        case "1" where relevantFlags == .command:
            performZoomAction(.actualPixels)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    func syncFromState() {
        guard let state else { return }

        if lastSessionRevision != state.sessionRevision {
            lastSessionRevision = state.sessionRevision
            lastGeometryRevision = state.imageGeometryRevision
            lastPixelSize = currentPixelSize() ?? .zero
            lastReportedZoomScale = -1
            lastReportedMinZoomScale = -1
            lastReportedFitToWindow = nil
            isFitToWindow = true
            needsCanvasFocus = (state.baseImage != nil)
            applyFitLayout(resetScroll: true)
        } else if lastGeometryRevision != state.imageGeometryRevision {
            lastGeometryRevision = state.imageGeometryRevision
            let newPixelSize = currentPixelSize() ?? .zero
            let pixelSizeChanged = abs(newPixelSize.width - lastPixelSize.width) > 0.5 ||
                abs(newPixelSize.height - lastPixelSize.height) > 0.5
            lastPixelSize = newPixelSize
            if pixelSizeChanged {
                if isFitToWindow {
                    applyFitLayout(resetScroll: true)
                } else {
                    applyZoom(zoomScale, isFit: false, anchorInViewport: nil, resetScroll: true)
                }
            }
        }

        if let cmd = state.pendingZoomCommand, cmd.id != lastHandledZoomCommandID {
            lastHandledZoomCommandID = cmd.id
            performZoomAction(cmd.action)
        }

        canvasView.needsDisplay = true
        focusCanvasIfNeeded()
    }

    private func focusCanvasIfNeeded() {
        guard needsCanvasFocus,
              let window,
              let state,
              state.baseImage != nil,
              state.pendingTextNormalizedPoint == nil,
              window.attachedSheet == nil,
              !canvasView.isHiddenOrHasHiddenAncestor,
              !canvasView.isTextInputActive else {
            return
        }
        let expectedSession = lastSessionRevision
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self,
                  let window,
                  let state = self.state,
                  self.lastSessionRevision == expectedSession,
                  state.baseImage != nil,
                  state.pendingTextNormalizedPoint == nil,
                  window.isVisible,
                  window.attachedSheet == nil,
                  !self.canvasView.isHiddenOrHasHiddenAncestor,
                  !self.canvasView.isTextInputActive else {
                return
            }
            if window.firstResponder !== self.canvasView {
                window.makeFirstResponder(self.canvasView)
            }
            if window.firstResponder === self.canvasView {
                self.needsCanvasFocus = false
            }
        }
    }

    private func currentPixelSize() -> CGSize? {
        guard let state, let baseImage = state.baseImage else { return nil }
        return HanCaptureZoomMath.imagePixelSize(for: baseImage, metadata: state.metadata)
    }

    private func currentBackingScale() -> CGFloat {
        max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? state?.metadata?.backingScale ?? 2.0)
    }

    private func performZoomAction(_ action: CaptureZoomCommand.Action) {
        guard let pixelSize = currentPixelSize() else { return }
        let viewportSize = contentView.bounds.size
        let backing = currentBackingScale()
        let fitZoom = HanCaptureZoomMath.fitZoomScale(
            pixelSize: pixelSize,
            backingScale: backing,
            viewportSize: viewportSize
        )

        switch action {
        case .fit:
            applyFitLayout(resetScroll: true)
        case .actualPixels:
            applyZoom(1.0, isFit: false, anchorInViewport: nil, resetScroll: false)
        case .stepIn:
            let next = HanCaptureZoomMath.nextZoomIn(from: zoomScale, fitZoom: fitZoom)
            applyZoom(next, isFit: false, anchorInViewport: nil, resetScroll: false)
        case .stepOut:
            let next = HanCaptureZoomMath.nextZoomOut(from: zoomScale, fitZoom: fitZoom)
            applyZoom(next, isFit: false, anchorInViewport: nil, resetScroll: false)
        }
    }

    private func recalculateLayoutIfNeeded(preserveCenterAnchor: Bool) {
        guard let pixelSize = currentPixelSize() else { return }
        let viewportSize = contentView.bounds.size
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }

        let backing = currentBackingScale()
        let fitZoom = HanCaptureZoomMath.fitZoomScale(
            pixelSize: pixelSize,
            backingScale: backing,
            viewportSize: viewportSize
        )
        let targetZoom = isFitToWindow ? fitZoom : HanCaptureZoomMath.clampZoom(zoomScale, fitZoom: fitZoom)
        let targetDocSize = HanCaptureZoomMath.documentSize(
            pixelSize: pixelSize,
            backingScale: backing,
            zoomScale: targetZoom,
            viewportSize: viewportSize
        )

        let zoomChanged = abs(targetZoom - zoomScale) > 0.0001
        let docSizeChanged = abs(canvasView.frame.width - targetDocSize.width) > 0.5 ||
            abs(canvasView.frame.height - targetDocSize.height) > 0.5
        let viewportChanged = abs(viewportSize.width - lastViewportSize.width) > 0.5 ||
            abs(viewportSize.height - lastViewportSize.height) > 0.5
        let backingChanged = abs(backing - lastBackingScale) > 0.01

        guard zoomChanged || docSizeChanged || viewportChanged || backingChanged else {
            return
        }

        applyZoom(
            targetZoom,
            isFit: isFitToWindow,
            anchorInViewport: nil,
            resetScroll: isFitToWindow || !preserveCenterAnchor || lastViewportSize == .zero
        )
    }

    private func applyFitLayout(resetScroll: Bool) {
        guard let pixelSize = currentPixelSize() else { return }
        let viewportSize = contentView.bounds.size
        let backing = currentBackingScale()
        let fitZoom = viewportSize.width > 0 && viewportSize.height > 0
            ? HanCaptureZoomMath.fitZoomScale(pixelSize: pixelSize, backingScale: backing, viewportSize: viewportSize)
            : 1.0
        applyZoom(fitZoom, isFit: true, anchorInViewport: nil, resetScroll: resetScroll)
    }

    private func applyZoom(
        _ requestedZoom: CGFloat,
        isFit: Bool,
        anchorInViewport: CGPoint?,
        resetScroll: Bool
    ) {
        guard let pixelSize = currentPixelSize() else { return }
        let viewportSize = contentView.bounds.size
        let backing = currentBackingScale()

        guard viewportSize.width > 0, viewportSize.height > 0 else {
            isFitToWindow = isFit
            zoomScale = requestedZoom
            lastBackingScale = backing
            canvasView.zoomScale = requestedZoom
            canvasView.backingScale = backing
            publishZoomStateIfNeeded(minZoom: HanCaptureZoomMath.minManualZoom)
            return
        }

        let fitZoom = HanCaptureZoomMath.fitZoomScale(
            pixelSize: pixelSize,
            backingScale: backing,
            viewportSize: viewportSize
        )
        let minZoom = HanCaptureZoomMath.minimumZoomScale(fitZoom: fitZoom)
        let targetZoom = isFit ? fitZoom : HanCaptureZoomMath.clampZoom(requestedZoom, fitZoom: fitZoom)

        let oldDocSize = canvasView.frame.size
        let oldOrigin = contentView.bounds.origin
        let oldViewport = lastViewportSize.width > 0 && lastViewportSize.height > 0 ? lastViewportSize : viewportSize
        let oldBacking = lastBackingScale > 0 ? lastBackingScale : backing
        let oldImageRect = oldDocSize.width > 0 && oldDocSize.height > 0
            ? HanCaptureZoomMath.imageRect(
                in: oldDocSize,
                pixelSize: pixelSize,
                backingScale: oldBacking,
                zoomScale: zoomScale
            )
            : .zero

        let anchorViewportPoint = anchorInViewport ?? CGPoint(
            x: oldViewport.width * 0.5,
            y: oldViewport.height * 0.5
        )
        let newAnchorViewportPoint = anchorInViewport ?? CGPoint(
            x: viewportSize.width * 0.5,
            y: viewportSize.height * 0.5
        )

        var anchorNorm: CGPoint?
        if !resetScroll, oldImageRect.width > 0, oldImageRect.height > 0 {
            let oldCanvasPoint = CGPoint(
                x: oldOrigin.x + anchorViewportPoint.x,
                y: oldOrigin.y + anchorViewportPoint.y
            )
            anchorNorm = CGPoint(
                x: (oldCanvasPoint.x - oldImageRect.minX) / oldImageRect.width,
                y: (oldCanvasPoint.y - oldImageRect.minY) / oldImageRect.height
            )
        }

        let newDocSize = HanCaptureZoomMath.documentSize(
            pixelSize: pixelSize,
            backingScale: backing,
            zoomScale: targetZoom,
            viewportSize: viewportSize
        )

        isFitToWindow = isFit
        zoomScale = targetZoom
        lastBackingScale = backing
        lastViewportSize = viewportSize
        canvasView.zoomScale = targetZoom
        canvasView.backingScale = backing
        if abs(canvasView.frame.width - newDocSize.width) > 0.5 ||
            abs(canvasView.frame.height - newDocSize.height) > 0.5 ||
            canvasView.frame.origin != .zero {
            canvasView.frame = CGRect(origin: .zero, size: newDocSize)
        }

        let newImageRect = HanCaptureZoomMath.imageRect(
            in: newDocSize,
            pixelSize: pixelSize,
            backingScale: backing,
            zoomScale: targetZoom
        )

        let rawOrigin: CGPoint
        if let anchorNorm {
            let newCanvasAnchor = CGPoint(
                x: newImageRect.minX + anchorNorm.x * newImageRect.width,
                y: newImageRect.minY + anchorNorm.y * newImageRect.height
            )
            rawOrigin = CGPoint(
                x: newCanvasAnchor.x - newAnchorViewportPoint.x,
                y: newCanvasAnchor.y - newAnchorViewportPoint.y
            )
        } else {
            // Center newly cropped/fitted content in viewport.
            rawOrigin = CGPoint(
                x: (newDocSize.width - viewportSize.width) * 0.5,
                y: (newDocSize.height - viewportSize.height) * 0.5
            )
        }

        let maxOriginX = max(0.0, newDocSize.width - viewportSize.width)
        let maxOriginY = max(0.0, newDocSize.height - viewportSize.height)
        let clampedOrigin = CGPoint(
            x: min(max(rawOrigin.x, 0.0), maxOriginX),
            y: min(max(rawOrigin.y, 0.0), maxOriginY)
        )
        contentView.setBoundsOrigin(clampedOrigin)
        reflectScrolledClipView(contentView)

        window?.invalidateCursorRects(for: canvasView)
        canvasView.needsDisplay = true
        publishZoomStateIfNeeded(minZoom: minZoom)
    }

    private func publishZoomStateIfNeeded(minZoom: CGFloat) {
        guard let state else { return }
        let reportedZoom = zoomScale
        let reportedFit = isFitToWindow
        if abs(reportedZoom - lastReportedZoomScale) < 0.0005 &&
            abs(minZoom - lastReportedMinZoomScale) < 0.0005 &&
            lastReportedFitToWindow == reportedFit {
            return
        }
        lastReportedZoomScale = reportedZoom
        lastReportedMinZoomScale = minZoom
        lastReportedFitToWindow = reportedFit
        let expectedSession = lastSessionRevision
        Task { @MainActor [weak state] in
            guard let state, state.sessionRevision == expectedSession else { return }
            state.syncViewZoomState(
                zoomScale: reportedZoom,
                minZoomScale: minZoom,
                isFitToWindow: reportedFit
            )
        }
    }
}

struct HanCaptureCanvasRepresentable: NSViewRepresentable {
    @ObservedObject var state: CaptureEditorState

    func makeNSView(context: Context) -> HanCaptureZoomScrollView {
        let scrollView = HanCaptureZoomScrollView()
        scrollView.state = state
        scrollView.canvasView.state = state
        return scrollView
    }

    func updateNSView(_ nsView: HanCaptureZoomScrollView, context: Context) {
        nsView.state = state
        nsView.canvasView.state = state
        nsView.syncFromState()
    }
}

// MARK: - SwiftUI Screenshot Editor View

struct HanCaptureEditorView: View {
    @ObservedObject var state: CaptureEditorState
    let onRecapture: () -> Void
    var onClose: (() -> Void)? = nil
    var onDragSaved: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()

            if state.pendingTextNormalizedPoint != nil {
                textInputBar
                Divider()
            }

            if state.pendingCropRect != nil {
                cropActionBar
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

    private func selectTool(_ tool: CaptureAnnotationTool) {
        state.selectedTool = tool
        if tool != .text {
            state.cancelPendingText()
        }
        if tool != .crop {
            state.cancelPendingCrop()
        }
    }

    private func setEditing(_ enabled: Bool) {
        state.isEditingEnabled = enabled
        if !enabled {
            state.selectedTool = .crop
            state.cancelPendingText()
            state.cancelPendingCrop()
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button {
                setEditing(!state.isEditingEnabled)
            } label: {
                Label("편집", systemImage: "pencil.and.outline")
            }
            .buttonStyle(.bordered)
            .tint(state.isEditingEnabled ? .accentColor : .secondary)
            .disabled(state.baseImage == nil)
            .accessibilityValue(state.isEditingEnabled ? "펼침" : "접힘")
            .help(state.isEditingEnabled ? "편집 도구 접기" : "자르기·화살표·도형·측정·펜·텍스트 도구 펼치기")

            if state.isEditingEnabled {
                HStack(spacing: 2) {
                    ForEach(CaptureAnnotationTool.allCases) { tool in
                        Button {
                            selectTool(tool)
                        } label: {
                            Image(systemName: tool.systemImage)
                                .frame(width: 22, height: 18)
                        }
                        .buttonStyle(.bordered)
                        .tint(state.selectedTool == tool ? .accentColor : .secondary)
                        .accessibilityLabel("\(tool.title) 도구")
                        .accessibilityAddTraits(state.selectedTool == tool ? .isSelected : [])
                        .help(tool.title)
                    }
                }

                Menu {
                    ForEach(CaptureColorPreset.presets) { preset in
                        Button {
                            state.selectedColor = preset
                        } label: {
                            Label(preset.name, systemImage: state.selectedColor == preset ? "checkmark.circle.fill" : "circle.fill")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(state.selectedColor.swiftUIColor)
                            .frame(width: 14, height: 14)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.35), lineWidth: 1))
                        Text(state.selectedColor.name)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("색상 \(state.selectedColor.name)")
                .help("주석 색상")

                Picker("굵기", selection: $state.strokeWidth) {
                    Text("얇게").tag(CGFloat(2.5))
                    Text("보통").tag(CGFloat(4.0))
                    Text("굵게").tag(CGFloat(7.0))
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 138)
                .accessibilityLabel("굵기")
                .help("주석 굵기")
            }

            Spacer(minLength: 8)

            if state.isEditingEnabled {
                Button {
                    state.clearAll()
                } label: {
                    Label("모두 지우기", systemImage: "trash")
                }
                .disabled(state.annotations.isEmpty)
            }

            if state.isCropped {
                Button {
                    state.restoreOriginalImage()
                } label: {
                    Label("원본 크기", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .help("자르기 전 원본 이미지 크기로 복원")
            }

            Button {
                state.undo()
            } label: {
                Label("실행 취소", systemImage: "arrow.uturn.backward")
                    .labelStyle(.iconOnly)
            }
            .disabled(!state.canUndo)
            .keyboardShortcut("z", modifiers: .command)
            .accessibilityLabel("실행 취소")
            .help("실행 취소 (⌘Z)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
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

    private var cropActionBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "crop")
                .foregroundStyle(.secondary)
            if let rect = state.pendingCropRect,
               let baseImage = state.baseImage {
                let pixelSize = HanCaptureZoomMath.imagePixelSize(for: baseImage, metadata: state.metadata)
                if let px = HanCapturePixelGeometry.pixelRect(
                    from: CGPoint(x: rect.minX, y: rect.minY),
                    to: CGPoint(x: rect.maxX, y: rect.maxY),
                    pixelSize: pixelSize
                ) {
                    Text("선택 영역: \(HanCapturePixelGeometry.labelText(x: px.x, y: px.y, width: px.width, height: px.height))")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                }
            }
            Spacer()
            Button("취소") {
                state.cancelPendingCrop()
            }
            Button("자르기 적용") {
                state.commitPendingCrop()
            }
            .buttonStyle(.borderedProminent)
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

    /// 확대·축소·100%·맞춤을 하나의 배율 메뉴로 통합한다. 단축키(⌘+ ⌘- ⌘1 ⌘0)는 보이지 않는 버튼이 그대로 유지한다.
    private var zoomMenu: some View {
        Menu {
            Button("확대 (⌘+)") { state.requestZoom(.stepIn) }
                .disabled(state.zoomScale >= HanCaptureZoomMath.maxZoom - 0.001)
            Button("축소 (⌘-)") { state.requestZoom(.stepOut) }
                .disabled(state.zoomScale <= state.minZoomScale + 0.001)
            Divider()
            Button {
                state.requestZoom(.actualPixels)
            } label: {
                Text(state.isActualPixelsZoom ? "✓ 실제 크기 100% (⌘1)" : "실제 크기 100% (⌘1)")
            }
            Button {
                state.requestZoom(.fit)
            } label: {
                Text(state.isFitToWindow ? "✓ 창에 맞춤 (⌘0)" : "창에 맞춤 (⌘0)")
            }
        } label: {
            Label("\(state.zoomPercentage)%", systemImage: "magnifyingglass")
                .monospacedDigit()
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(state.baseImage == nil)
        .accessibilityLabel("확대 비율")
        .accessibilityValue("\(state.zoomPercentage)%")
        .help("확대·축소·맞춤. 트랙패드 핀치로 확대, 스크롤로 이동합니다.")
        .background(zoomShortcutButtons)
    }

    private var zoomShortcutButtons: some View {
        Group {
            Button("") { state.requestZoom(.stepOut) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(state.zoomScale <= state.minZoomScale + 0.001)
            Button("") { state.requestZoom(.stepIn) }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(state.zoomScale >= HanCaptureZoomMath.maxZoom - 0.001)
            Button("") { state.requestZoom(.actualPixels) }
                .keyboardShortcut("1", modifiers: .command)
            Button("") { state.requestZoom(.fit) }
                .keyboardShortcut("0", modifiers: .command)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if let live = state.liveMeasurementText {
                    Text(live)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                } else if let err = state.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if let msg = state.statusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let meta = state.metadata {
                    let cropSuffix = state.isCropped ? " · 잘림" : ""
                    Text("\(meta.sourceLabel) · \(Int(meta.pixelSize.width))×\(Int(meta.pixelSize.height))px (\(String(format: "%.0fx", meta.backingScale)))\(cropSuffix)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            if state.baseImage != nil {
                zoomMenu
            }

            Menu("다른 작업") {
                Button("다시 캡처") {
                    onRecapture()
                }
                if let onClose {
                    Button("닫기 (Esc: 복사 후 닫기)") {
                        onClose()
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                state.copyToClipboard()
            } label: {
                Label("복사", systemImage: "doc.on.doc")
            }
            .disabled(state.baseImage == nil)
            .help("클립보드에 복사")

            CaptureSaveDragButton(
                save: state.saveWithPanel,
                makeFile: state.makeDragFile,
                enabled: state.baseImage != nil,
                onSuccessfulDrop: { [revision = state.sessionRevision] in
                    if state.sessionRevision == revision, state.copyToClipboard() {
                        onDragSaved?()
                    }
                }
            )
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

private struct CaptureSaveDragButton: NSViewRepresentable {
    let save: () -> Void
    let makeFile: () -> (URL, Data)?
    let enabled: Bool
    var onSuccessfulDrop: (() -> Void)?

    func makeNSView(context: Context) -> CaptureSaveDragNSButton {
        let button = CaptureSaveDragNSButton(frame: .zero)
        button.title = "저장"
        button.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.bezelStyle = .rounded
        button.bezelColor = .controlAccentColor
        button.target = button
        button.action = #selector(CaptureSaveDragNSButton.saveClick)
        button.toolTip = "클릭하여 PNG 저장 · 끌어서 이미지 파일 내보내기"
        button.onSuccessfulDrop = onSuccessfulDrop
        return button
    }

    func updateNSView(_ nsView: CaptureSaveDragNSButton, context: Context) {
        nsView.save = save
        nsView.makeFile = makeFile
        nsView.isEnabled = enabled
        nsView.onSuccessfulDrop = onSuccessfulDrop
    }
}

private final class CaptureSaveDragNSButton: NSButton, NSDraggingSource {
    var save: (() -> Void)?
    var makeFile: () -> (URL, Data)? = { nil }
    var onSuccessfulDrop: (() -> Void)? = nil
    private var pendingOnSuccessfulDrop: (() -> Void)?
    private var pendingDragFile: URL?
    private static var dragFiles: Set<URL> = []
    private static let terminationObserver = NotificationCenter.default.addObserver(
        forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { _ in
        MainActor.assumeIsolated {
            for file in CaptureSaveDragNSButton.dragFiles {
                CaptureSaveDragNSButton.removeDragFile(file)
            }
        }
    }

    private static func removeDragFile(_ url: URL) {
        guard dragFiles.remove(url) != nil else { return }
        // 직접 생성한 파일과 빈 폴더만 정리한다.
        _ = unlink(url.path)
        _ = rmdir(url.deletingLastPathComponent().path)
    }

    @objc func saveClick() {
        save?()
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = event.locationInWindow
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let p = next.locationInWindow
            if next.type == .leftMouseUp {
                if bounds.contains(convert(p, from: nil)) {
                    performClick(nil)
                }
                return
            }
            guard hypot(p.x - start.x, p.y - start.y) >= 4 else { continue }
            guard let (url, data) = makeFile() else { return }
            _ = Self.terminationObserver
            Self.dragFiles.insert(url)
            guard let image = NSImage(data: data) else {
                Self.removeDragFile(url)
                return
            }
            pendingDragFile = url
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            item.setData(data, forType: .png)
            let dragItem = NSDraggingItem(pasteboardWriter: item)
            let localPoint = convert(p, from: nil)
            let scale = 80 / max(1, max(image.size.width, image.size.height))
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            dragItem.setDraggingFrame(NSRect(origin: localPoint, size: size), contents: image)
            pendingOnSuccessfulDrop = onSuccessfulDrop
            beginDraggingSession(with: [dragItem], event: next, source: self)
            return
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        if let url = pendingDragFile {
            pendingDragFile = nil
            if operation == .copy {
                // 드롭 대상 앱이 종료 통지 뒤에 파일을 읽는 경우도 있다.
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    CaptureSaveDragNSButton.removeDragFile(url)
                }
            } else {
                Self.removeDragFile(url)
            }
        }
        if operation == .copy {
            pendingOnSuccessfulDrop?()
        }
        pendingOnSuccessfulDrop = nil
    }
}
