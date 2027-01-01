import AppKit
import HTTThemeCore
import Foundation
import SwiftUI

/// Reads Claude Code's non-secret cached account metadata only. The OAuth
/// credential file and Keychain token are intentionally outside this path.
enum ClaudePlanStore {
    private static let accountMetadataURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude.json")

    static func readTitle() -> String? {
        guard let data = try? Data(contentsOf: accountMetadataURL) else { return nil }
        return ClaudePlanCore.title(fromAccountMetadata: data)
    }
}

/// Reads the cache file that `claude-statusline.sh` writes from Claude Code's
/// official statusLine payload. Purely local file I/O — no network calls.
enum ClaudeUsageStore {
    static let cacheURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library")
        .appendingPathComponent("Application Support")
        .appendingPathComponent("CCMB")
        .appendingPathComponent("claude-usage-v1.json")

    private struct CacheFile: Decodable {
        let model: String?
        let weeklyUsedPercent: Double?
        let weeklyResetsAtEpoch: Double?
        let fiveHourUsedPercent: Double?
        let fiveHourResetsAtEpoch: Double?
        let contextUsedPercent: Double?
        let contextRemainingPercent: Double?
        let sessionCostUSD: Double?
        let publishedAt: String?
    }

    static func read() -> ClaudeUsageSnapshot? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        guard let raw = try? JSONDecoder().decode(CacheFile.self, from: data) else { return nil }

        let publishedAt = raw.publishedAt.flatMap { iso8601Formatter.date(from: $0) }
        let hasQuota = raw.weeklyUsedPercent != nil || raw.fiveHourUsedPercent != nil
        return ClaudeUsageSnapshot(
            quotaSource: hasQuota ? "claude-statusline" : nil,
            model: raw.model,
            weeklyUsedPercent: raw.weeklyUsedPercent,
            weeklyResetsAt: raw.weeklyResetsAtEpoch.map { Date(timeIntervalSince1970: $0) },
            fiveHourUsedPercent: raw.fiveHourUsedPercent,
            fiveHourResetsAt: raw.fiveHourResetsAtEpoch.map { Date(timeIntervalSince1970: $0) },
            contextUsedPercent: raw.contextUsedPercent,
            contextRemainingPercent: raw.contextRemainingPercent,
            sessionCostUSD: raw.sessionCostUSD,
            publishedAt: publishedAt
        )
    }
}

/// A single label/value metric row inside a usage panel column. Callers
/// (main.swift) format `label`/`value`/`detail` from `RateLimitSnapshot` /
/// `ClaudeUsageSnapshot` — the view only lays out already-formatted text and
/// never parses it back apart.
struct UsagePanelRow {
    let label: String
    let value: String
    /// Optional second line spanning the full row width (e.g. an exact
    /// reset date/time for a per-model weekly limit row).
    let detail: String?
    let detailAlignment: NSTextAlignment
    let valueColor: NSColor?
    let isEmphasized: Bool
    let accessibilityLabel: String
    let action: UsagePanelRowAction?

    init(
        label: String,
        value: String,
        detail: String? = nil,
        detailAlignment: NSTextAlignment = .left,
        valueColor: NSColor? = nil,
        isEmphasized: Bool = false,
        accessibilityLabel: String? = nil,
        action: UsagePanelRowAction? = nil
    ) {
        self.label = label
        self.value = value
        self.detail = detail
        self.detailAlignment = detailAlignment
        self.valueColor = valueColor
        self.isEmphasized = isEmphasized
        self.action = action
        if let accessibilityLabel {
            self.accessibilityLabel = accessibilityLabel
        } else {
            self.accessibilityLabel = detail.map { "\(label) \(value), \($0)" } ?? "\(label) \(value)"
        }
    }
}

struct UsagePanelRowAction {
    let title: String
    let accessibilityLabel: String
    let handler: () -> Void
}

/// The column's single most important number, shown as a compact ring with
/// a centered percentage and a caption describing what it measures.
struct UsagePanelQuota {
    enum DisplayStyle {
        case ring
        case prominentValue
    }

    let caption: String
    let percentText: String
    /// Remaining fraction (0...1) the ring fills in.
    let fraction: Double
    let color: NSColor
    let accessibilityValue: String
    let displayStyle: DisplayStyle

    init(
        caption: String,
        percentText: String,
        fraction: Double,
        color: NSColor,
        accessibilityValue: String,
        displayStyle: DisplayStyle = .ring
    ) {
        self.caption = caption
        self.percentText = percentText
        self.fraction = fraction
        self.color = color
        self.accessibilityValue = accessibilityValue
        self.displayStyle = displayStyle
    }
}

/// A single recovery/refresh action attached to a quota group, e.g. the
/// Gemini 온라인 bay's 연결/새로고침 button. The handler runs on the main
/// actor from the button's own action.
struct UsagePanelGroupAction {
    let title: String
    let accessibilityLabel: String
    let handler: () -> Void
}

/// One labeled bay of quota rings inside a provider column. Gemini uses two
/// of these as peer groups — `Gemini CLI`(Antigravity) and `Gemini 온라인`
/// (gemini.google.com) — each with its own 세션/주간 ring pair sourced only
/// from that group's own data.
struct UsagePanelQuotaGroup {
    let title: String
    /// Small trailing context after the title, e.g. "Antigravity".
    let contextLabel: String?
    /// Quiet "사용 중" tag marking the currently preferred routing path.
    /// Rendered as a structural accent, never as an alert.
    let badgeText: String?
    /// Up to two rings, sharing the column's standard ring grid.
    let quotas: [UsagePanelQuota]
    /// Optional gradient per quota, parallel to `quotas`.
    let quotaGradients: [[NSColor]?]
    /// Concise secondary lines under the rings (reset captions, freshness).
    let detailLines: [String]
    /// Connection/stale/parse-failure state, kept calm and separate from
    /// the column-level status band.
    let statusLine: String?
    let statusColor: NSColor
    let action: UsagePanelGroupAction?
    let glyph: BKIconGlyph

    init(
        title: String,
        contextLabel: String? = nil,
        badgeText: String? = nil,
        quotas: [UsagePanelQuota] = [],
        quotaGradients: [[NSColor]?] = [],
        detailLines: [String] = [],
        statusLine: String? = nil,
        statusColor: NSColor = CCMBColors.secondary,
        action: UsagePanelGroupAction? = nil,
        glyph: BKIconGlyph = .gauge
    ) {
        self.title = title
        self.contextLabel = contextLabel
        self.badgeText = badgeText
        self.quotas = quotas
        self.quotaGradients = quotaGradients
        self.detailLines = detailLines
        self.statusLine = statusLine
        self.statusColor = statusColor
        self.action = action
        self.glyph = glyph
    }
}

/// A compact labeled group of metric rows, replacing the old undifferentiated
/// row list below the rings. A `nil` title renders the rows without a header.
struct UsagePanelRowGroup {
    let title: String?
    let glyph: BKIconGlyph
    let rows: [UsagePanelRow]

    init(title: String? = nil, glyph: BKIconGlyph = .gauge, rows: [UsagePanelRow]) {
        self.title = title
        self.glyph = glyph
        self.rows = rows
    }
}

/// One bucket of work drawn in a column's strip: the ordinary meter, or a
/// worker/model meter (Codex Spark, Claude Fable) measured alongside it.
struct UsageHistorySeries {
    /// Short name used in hover text, e.g. "주간" or "Spark". Empty for a
    /// strip with a single bucket, which keeps its plain amount readout.
    let label: String
    /// Stored oldest-first. Only real readings; short histories are padded at
    /// draw time rather than in the data, and each sample keeps the timestamp
    /// of the refresh it came from so hovering a bar can report it.
    let samples: [UsageConsumptionSample]
    let color: NSColor
    /// Samples further apart than this are not connected. `nil` lets the
    /// chart derive a threshold from the samples themselves.
    var gapSeconds: TimeInterval? = nil
    /// Baseline segment of each sample, in `samples` order. A line is also
    /// left open where the segment changes. `nil` when the source has none.
    var segmentKeys: [Int]? = nil
}

/// Compact bar strip showing how much the column's metric was consumed at each
/// refresh, drawn directly under the column title.
struct UsageHistoryStrip {
    let caption: String
    /// Buckets stacked into one bar per refresh, ordinary meter first. All
    /// series share `unitSuffix`; a bucket measured in a different unit must
    /// not be stacked here.
    let series: [UsageHistorySeries]
    /// Slots the strip always draws, so the chart keeps a constant width.
    /// Filled from the left with the newest reading first.
    let slotCount: Int
    /// Appended to a hovered bar's value, e.g. " 크레딧" or "%".
    let unitSuffix: String
    let accessibilityValue: String
    /// Where the numbers come from and as of when, e.g. "NAS 기록 18:53 기준".
    let sourceNote: String?
    /// Opt-in: the trend chart shades stretches in which a series stopped
    /// reporting for longer than its own gap threshold and labels them
    /// "수집 누락", so uncollected time reads differently from a real zero.
    let marksMissingCollection: Bool

    init(
        caption: String,
        series: [UsageHistorySeries],
        slotCount: Int,
        unitSuffix: String,
        accessibilityValue: String,
        sourceNote: String? = nil,
        marksMissingCollection: Bool = false
    ) {
        self.caption = caption
        self.series = series
        self.slotCount = slotCount
        self.unitSuffix = unitSuffix
        self.accessibilityValue = accessibilityValue
        self.sourceNote = sourceNote
        self.marksMissingCollection = marksMissingCollection
    }

    /// Single-bucket strip, the shape Gemini and Grok still use.
    init(
        caption: String,
        samples: [UsageConsumptionSample],
        slotCount: Int,
        unitSuffix: String,
        color: NSColor,
        accessibilityValue: String
    ) {
        self.init(
            caption: caption,
            series: [UsageHistorySeries(label: "", samples: samples, color: color)],
            slotCount: slotCount,
            unitSuffix: unitSuffix,
            accessibilityValue: accessibilityValue
        )
    }

    /// The ordinary meter's colour, used for the column's identity mark.
    var color: NSColor { series.first?.color ?? CCMBColors.accent }
}

struct UsagePanelColumn {
    let title: String
    let accentColor: NSColor
    let quota: UsagePanelQuota?
    /// Optional companion quota shown to the right of the primary ring.
    /// Claude uses this for its weekly window beside the 5-hour session.
    let secondaryQuota: UsagePanelQuota?
    /// Optional third quota ring shown to the right of `secondaryQuota`.
    /// Claude uses this for its overall weekly window when a model-specific
    /// (Fable) weekly limit has already taken the secondary ring slot.
    let tertiaryQuota: UsagePanelQuota?
    /// Optional fourth quota ring. Gemini uses four compact peer rings for
    /// CLI session/weekly and online session/weekly.
    let quaternaryQuota: UsagePanelQuota?
    /// When non-empty, the plain ring row is replaced by these labeled bays
    /// (Gemini: CLI vs. 온라인) and `quota`/`secondaryQuota`/`tertiaryQuota`
    /// are ignored.
    let quotaGroups: [UsagePanelQuotaGroup]
    /// Metric rows in compact labeled groups.
    let rowGroups: [UsagePanelRowGroup]
    /// Account identity and refresh age are laid out in separate, shared-height
    /// footer bands so all columns line up immediately above the chart.
    let accountLines: [String]
    let refreshLine: String?
    /// Additional status such as a fetch failure or backoff countdown.
    let statusLines: [String]
    let statusColor: NSColor
    /// When set, the *primary* quota ring is drawn as a multi-color sweep
    /// through these colors instead of a solid `quota.color` stroke. Gemini
    /// uses this for Google's four brand colors so it never reads as a
    /// single solid accent the way Codex/Claude do; `nil` for every other
    /// column preserves the existing solid-ring look exactly.
    let primaryQuotaGradientColors: [NSColor]?
    let secondaryQuotaGradientColors: [NSColor]?
    /// Optional extra ring row below the plain ring row, on the same
    /// equal-width grid. Gemini uses it for the optional third account.
    let supplementalQuotas: [UsagePanelQuota]

    init(
        title: String,
        accentColor: NSColor,
        quota: UsagePanelQuota?,
        secondaryQuota: UsagePanelQuota?,
        tertiaryQuota: UsagePanelQuota? = nil,
        quaternaryQuota: UsagePanelQuota? = nil,
        quotaGroups: [UsagePanelQuotaGroup] = [],
        rowGroups: [UsagePanelRowGroup],
        accountLines: [String],
        refreshLine: String?,
        statusLines: [String],
        statusColor: NSColor,
        primaryQuotaGradientColors: [NSColor]? = nil,
        secondaryQuotaGradientColors: [NSColor]? = nil,
        supplementalQuotas: [UsagePanelQuota] = []
    ) {
        self.title = title
        self.accentColor = accentColor
        self.quota = quota
        self.secondaryQuota = secondaryQuota
        self.tertiaryQuota = tertiaryQuota
        self.quaternaryQuota = quaternaryQuota
        self.quotaGroups = quotaGroups
        self.rowGroups = rowGroups
        self.accountLines = accountLines
        self.refreshLine = refreshLine
        self.statusLines = statusLines
        self.statusColor = statusColor
        self.primaryQuotaGradientColors = primaryQuotaGradientColors
        self.secondaryQuotaGradientColors = secondaryQuotaGradientColors
        self.supplementalQuotas = supplementalQuotas
    }

    /// Every metric row across all groups, in display order.
    var allRows: [UsagePanelRow] { rowGroups.flatMap(\.rows) }
}

struct UsagePanelModel {
    let codex: UsagePanelColumn
    let claude: UsagePanelColumn
    let gemini: UsagePanelColumn
    let grok: UsagePanelColumn
}

/// Compact circular progress indicator used for a column's primary quota.
private final class UsageRingView: NSView {
    private static let tickCount = 36
    private static let ornamentInset: CGFloat = 7.5

    var lineWidth: CGFloat = 4.5
    var trackColor: NSColor = CCMBColors.line {
        didSet { needsDisplay = true }
    }
    var progressColor: NSColor = CCMBColors.accent {
        didSet { needsDisplay = true }
    }
    var fraction: Double = 0 {
        didSet { needsDisplay = true }
    }
    /// When set, the progress arc is filled with a sweep through these colors
    /// instead of stroked in `progressColor`. Used for Gemini's four-color
    /// brand mark so its quota ring never reads as one flat accent.
    var gradientColors: [NSColor]? {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let clampedFraction = min(max(fraction, 0), 1)
        drawTicks(fraction: clampedFraction)

        // The campaign artwork's ring has a quiet instrument-like face, an
        // illuminated quota arc, and a fine halo of ticks. Keep those layers
        // inside this code-native view so the result remains sharp at every
        // display scale and adapts naturally to light and dark appearances.
        let inset = Self.ornamentInset
        let rect = bounds.insetBy(dx: inset, dy: inset)
        guard rect.width > 0, rect.height > 0 else { return }
        let diameter = min(rect.width, rect.height)
        let squareRect = NSRect(
            x: rect.midX - diameter / 2,
            y: rect.midY - diameter / 2,
            width: diameter,
            height: diameter
        )
        let center = NSPoint(x: squareRect.midX, y: squareRect.midY)
        let radius = diameter / 2

        let face = NSBezierPath(ovalIn: squareRect.insetBy(dx: lineWidth / 2, dy: lineWidth / 2))
        BKStyleTokens.currentPalette.surface.withAlphaComponent(0.16).setFill()
        face.fill()

        let innerRim = NSBezierPath()
        innerRim.appendArc(
            withCenter: center,
            radius: max(0, radius - lineWidth - 2),
            startAngle: 0,
            endAngle: 360
        )
        innerRim.lineWidth = 1
        CCMBColors.ink.withAlphaComponent(0.08).setStroke()
        innerRim.stroke()

        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = lineWidth
        trackColor.setStroke()
        track.stroke()

        guard clampedFraction > 0 else { return }
        let progress = NSBezierPath()
        // Matches the reference gauge: the arc starts at the 6 o'clock position
        // (90° in this flipped view) and sweeps counterclockwise on screen,
        // which in flipped coordinates means the angle decreases.
        let startAngle: CGFloat = 90
        let endAngle = startAngle - CGFloat(clampedFraction) * 360
        progress.appendArc(withCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        progress.lineWidth = lineWidth
        progress.lineCapStyle = .round

        NSGraphicsContext.saveGraphicsState()
        let glow = NSShadow()
        glow.shadowOffset = .zero
        glow.shadowBlurRadius = 4
        glow.shadowColor = endpointColor(for: clampedFraction).withAlphaComponent(0.42)
        glow.set()
        if let gradientColors, gradientColors.count >= 2 {
            drawGradientProgress(progress, colors: gradientColors, rect: squareRect)
        } else {
            progressColor.setStroke()
            progress.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()

        let sheen = progress.copy() as! NSBezierPath
        sheen.lineWidth = 1
        NSColor.white.withAlphaComponent(0.34).setStroke()
        sheen.stroke()

        drawEndpoint(center: center, radius: radius, fraction: clampedFraction)
    }

    private func drawTicks(fraction: Double) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let outerRadius = min(bounds.width, bounds.height) / 2 - 0.75
        let innerRadius = outerRadius - 2.25

        for index in 0..<Self.tickCount {
            let tickFraction = Double(index) / Double(Self.tickCount)
            let angle = .pi * 0.5 - CGFloat(tickFraction) * 2 * .pi
            let path = NSBezierPath()
            path.lineWidth = 0.9
            path.lineCapStyle = .round
            path.move(to: NSPoint(
                x: center.x + cos(angle) * innerRadius,
                y: center.y + sin(angle) * innerRadius
            ))
            path.line(to: NSPoint(
                x: center.x + cos(angle) * outerRadius,
                y: center.y + sin(angle) * outerRadius
            ))

            if tickFraction <= fraction {
                ringColor(at: tickFraction).withAlphaComponent(0.76).setStroke()
            } else {
                trackColor.withAlphaComponent(0.38).setStroke()
            }
            path.stroke()
        }
    }

    private func drawEndpoint(center: NSPoint, radius: CGFloat, fraction: Double) {
        let angle = .pi * 0.5 - CGFloat(fraction) * 2 * .pi
        let point = NSPoint(
            x: center.x + cos(angle) * radius,
            y: center.y + sin(angle) * radius
        )
        let color = endpointColor(for: fraction)

        NSGraphicsContext.saveGraphicsState()
        let glow = NSShadow()
        glow.shadowOffset = .zero
        glow.shadowBlurRadius = 5
        glow.shadowColor = color.withAlphaComponent(0.7)
        glow.set()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)).fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.86).setFill()
        NSBezierPath(ovalIn: NSRect(x: point.x - 1.25, y: point.y - 1.25, width: 2.5, height: 2.5)).fill()
    }

    private func endpointColor(for fraction: Double) -> NSColor {
        ringColor(at: max(0, fraction - 0.001))
    }

    private func ringColor(at fraction: Double) -> NSColor {
        guard let gradientColors, !gradientColors.isEmpty else { return progressColor }
        let index = min(
            gradientColors.count - 1,
            Int(fraction * Double(gradientColors.count))
        )
        return gradientColors[index]
    }

    /// Fills the swept arc with a diagonal linear gradient through
    /// `colors`, by converting the stroke into a fillable outline (via
    /// `CGPath`'s stroking copy) and clipping to it before drawing the
    /// gradient across the ring's own bounding box.
    private func drawGradientProgress(_ progress: NSBezierPath, colors: [NSColor], rect: NSRect) {
        guard let gradient = NSGradient(colors: colors) else {
            progressColor.setStroke()
            progress.stroke()
            return
        }
        let strokedOutline = progress.ccmbCGPath.copy(
            strokingWithWidth: progress.lineWidth,
            lineCap: .round,
            lineJoin: .round,
            miterLimit: 1,
            transform: .identity
        )

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath.ccmbMakePath(from: strokedOutline).addClip()
        // The stroked outline extends half a line width beyond `rect`.
        // Drawing the gradient only inside `rect` clipped that outer half at
        // all four extrema, making Gemini's circle look square-cropped.
        // The outline clip still limits paint to the ring itself, so using
        // the full view bounds here restores the complete round stroke.
        gradient.draw(in: bounds, angle: 45)
        NSGraphicsContext.restoreGraphicsState()
    }
}

private extension NSBezierPath {
    /// Hand-converted from the path's own element list. Named distinctly
    /// (not `cgPath`) so this never collides with AppKit's own same-named
    /// convenience on newer macOS SDKs.
    var ccmbCGPath: CGPath {
        let path = CGMutablePath()
        var points = [CGPoint](repeating: .zero, count: 3)
        for index in 0..<elementCount {
            switch element(at: index, associatedPoints: &points) {
            case .moveTo:
                path.move(to: points[0])
            case .lineTo:
                path.addLine(to: points[0])
            case .curveTo, .cubicCurveTo:
                path.addCurve(to: points[2], control1: points[0], control2: points[1])
            case .quadraticCurveTo:
                path.addQuadCurve(to: points[1], control: points[0])
            case .closePath:
                path.closeSubpath()
            @unknown default:
                break
            }
        }
        return path
    }

    /// Named distinctly (not `init(cgPath:)`) so this never collides with
    /// AppKit's own same-signature convenience on newer macOS SDKs.
    static func ccmbMakePath(from cgPath: CGPath) -> NSBezierPath {
        let path = NSBezierPath()
        cgPath.applyWithBlock { elementPointer in
            let element = elementPointer.pointee
            switch element.type {
            case .moveToPoint:
                path.move(to: element.points[0])
            case .addLineToPoint:
                path.line(to: element.points[0])
            case .addQuadCurveToPoint:
                let currentPoint = path.currentPoint
                let control = element.points[0]
                let end = element.points[1]
                let control1 = NSPoint(
                    x: currentPoint.x + (control.x - currentPoint.x) * 2 / 3,
                    y: currentPoint.y + (control.y - currentPoint.y) * 2 / 3
                )
                let control2 = NSPoint(
                    x: end.x + (control.x - end.x) * 2 / 3,
                    y: end.y + (control.y - end.y) * 2 / 3
                )
                path.curve(to: end, controlPoint1: control1, controlPoint2: control2)
            case .addCurveToPoint:
                path.curve(to: element.points[2], controlPoint1: element.points[0], controlPoint2: element.points[1])
            case .closeSubpath:
                path.close()
            @unknown default:
                break
            }
        }
        return path
    }
}

/// A single rounded metric row: a leading label, a trailing value, and an
/// optional full-width detail line (e.g. an exact reset date/time).
private final class UsageRowBackgroundView: NSView {
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // Read-only metrics are table rows, not controls. A single hairline
        // separates them without the rounded filled surface used by buttons.
        CCMBColors.line.setFill()
        NSBezierPath.fill(NSRect(x: 4, y: bounds.maxY - 1, width: max(0, bounds.width - 8), height: 1))
    }
}

private final class UsageMetricRowView: NSView {
    private static let horizontalInset: CGFloat = 8
    private static let firstLineHeight: CGFloat = 15
    static let detailLineHeight: CGFloat = 12
    private static let maximumLabelWidthFraction: CGFloat = 0.55
    private static let minimumValueWidth: CGFloat = 88

    private let backgroundView = UsageRowBackgroundView()
    private let labelField = UsageMetricRowView.makeLabel(color: CCMBColors.secondary, size: 11.5, weight: .regular)
    private let valueField: NSTextField = {
        let field = UsageMetricRowView.makeLabel(color: CCMBColors.ink, size: 12, weight: .regular)
        field.alignment = .right
        return field
    }()
    private let detailField: NSTextField = {
        let field = UsageMetricRowView.makeLabel(color: CCMBColors.secondary, size: 10, weight: .regular)
        field.maximumNumberOfLines = 0
        field.cell?.usesSingleLineMode = false
        return field
    }()
    private let actionButton: NSButton = {
        let button = RolloverButton(title: "", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11, weight: .medium)
        return button
    }()
    private var actionHandler: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(backgroundView)
        addSubview(labelField)
        addSubview(valueField)
        addSubview(detailField)
        addSubview(actionButton)
        actionButton.target = self
        actionButton.action = #selector(performAction)
    }

    @objc private func performAction() {
        actionHandler?()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeLabel(color: NSColor, size: CGFloat, weight: NSFont.Weight) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.lineBreakMode = .byClipping
        return field
    }

    func apply(_ row: UsagePanelRow, width: CGFloat, height: CGFloat, theme: UsagePanelTheme) {
        labelField.stringValue = row.label
        labelField.textColor = BKStyleTokens.secondaryInk
        valueField.stringValue = row.value
        valueField.isHidden = row.value.isEmpty
        valueField.textColor = row.valueColor ?? BKStyleTokens.bodyInk
        valueField.font = .systemFont(ofSize: 12, weight: row.isEmphasized ? .bold : .regular)
        let hasDetail = row.detail != nil
        detailField.stringValue = row.detail ?? ""
        detailField.isHidden = !hasDetail
        detailField.textColor = BKStyleTokens.mutedInk
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = row.detailAlignment
        paragraph.minimumLineHeight = Self.detailLineHeight
        paragraph.maximumLineHeight = Self.detailLineHeight
        paragraph.paragraphSpacing = 0
        paragraph.paragraphSpacingBefore = 0
        detailField.attributedStringValue = NSAttributedString(string: row.detail ?? "", attributes: [
            .font: NSFont.systemFont(ofSize: 10),
            .foregroundColor: detailField.textColor ?? CCMBColors.secondary,
            .paragraphStyle: paragraph
        ])
        if let action = row.action {
            actionButton.isHidden = false
            actionButton.title = action.title
            actionButton.setAccessibilityLabel(action.accessibilityLabel)
            actionHandler = action.handler
        } else {
            actionButton.isHidden = true
            actionHandler = nil
        }
        setAccessibilityElement(true)
        setAccessibilityLabel(row.accessibilityLabel)

        backgroundView.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let inset = Self.horizontalInset
        let firstLineY = hasDetail ? 5 : (height - Self.firstLineHeight) / 2
        let labelWidth: CGFloat
        if row.value.isEmpty {
            let buttonWidth = row.action == nil ? 0 : actionButton.intrinsicContentSize.width + 16
            labelWidth = max(0, width - inset * 2 - buttonWidth)
        } else {
            let desiredLabelWidth = ceil(labelField.intrinsicContentSize.width) + 4
            let maximumLabelWidth = width * Self.maximumLabelWidthFraction - inset
            let valueProtectedWidth = width - inset * 2 - Self.minimumValueWidth
            labelWidth = max(0, min(desiredLabelWidth, maximumLabelWidth, valueProtectedWidth))
        }
        labelField.frame = NSRect(x: inset, y: firstLineY, width: labelWidth, height: Self.firstLineHeight)
        if row.value.isEmpty {
            valueField.frame = .zero
        } else {
            let valueX = inset + labelWidth
            let buttonWidth = row.action == nil ? 0 : actionButton.intrinsicContentSize.width + 8
            let valueWidth = max(0, width - valueX - inset - buttonWidth)
            valueField.frame = NSRect(x: valueX, y: firstLineY, width: valueWidth, height: Self.firstLineHeight)
        }

        if row.action == nil {
            actionButton.frame = .zero
        } else {
            let buttonWidth = min(120, max(52, actionButton.intrinsicContentSize.width + 12))
            actionButton.frame = NSRect(
                x: width - inset - buttonWidth,
                y: firstLineY - 1,
                width: buttonWidth,
                height: 20
            )
        }

        if hasDetail {
            let detailY = firstLineY + Self.firstLineHeight
            let lineCount = (row.detail ?? "").components(separatedBy: "\n").count
            detailField.frame = NSRect(x: inset, y: detailY, width: max(0, width - inset * 2), height: CGFloat(lineCount) * Self.detailLineHeight + (lineCount > 1 ? 4 : 0))
        } else {
            detailField.frame = .zero
        }
    }
}

private final class ProviderTitleMarkView: NSView {
    enum Style {
        case codex, claude, gemini, grok

        init(providerTitle: String) {
            if providerTitle.hasPrefix("Claude") {
                self = .claude
            } else if providerTitle.hasPrefix("Gemini") {
                self = .gemini
            } else if providerTitle.hasPrefix("Grok") {
                self = .grok
            } else {
                self = .codex
            }
        }
    }

    var style: Style = .codex { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        switch style {
        case .codex: drawCodexMark()
        case .claude: drawClaudeMark()
        case .gemini: drawGeminiMark()
        case .grok: drawGrokMark()
        }
    }

    /// Compact six-lobed knot silhouette, kept inside a one-point safety
    /// margin so the OpenAI/Codex mark never clips at menu scale.
    private func drawCodexMark() {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let path = NSBezierPath()
        path.lineWidth = 1.45
        path.lineCapStyle = .round
        for index in 0..<6 {
            let angle = CGFloat(index) * .pi / 3 - .pi / 2
            let next = angle + .pi / 3
            let p1 = NSPoint(x: center.x + cos(angle) * 5, y: center.y + sin(angle) * 5)
            let p2 = NSPoint(x: center.x + cos(next) * 5, y: center.y + sin(next) * 5)
            let control = NSPoint(x: center.x + cos(angle + .pi / 6) * 2.2, y: center.y + sin(angle + .pi / 6) * 2.2)
            path.move(to: p1)
            path.curve(to: p2, controlPoint1: control, controlPoint2: control)
        }
        UsageBrandColors.codex.setStroke()
        path.stroke()
    }

    /// Claude's characteristic radial burst, using the requested terracotta.
    private func drawClaudeMark() {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let path = NSBezierPath()
        path.lineWidth = 1.55
        path.lineCapStyle = .round
        for index in 0..<8 {
            let angle = CGFloat(index) * .pi / 4
            path.move(to: NSPoint(x: center.x + cos(angle) * 1.7, y: center.y + sin(angle) * 1.7))
            path.line(to: NSPoint(x: center.x + cos(angle) * 5.3, y: center.y + sin(angle) * 5.3))
        }
        UsageBrandColors.claude.setStroke()
        path.stroke()
    }

    /// Four-color Gemini sparkle. Each arm owns one Google brand color so
    /// the 14pt mark stays crisp instead of collapsing a gradient to gray.
    private func drawGeminiMark() {
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        let points = [
            NSPoint(x: c.x, y: 1), NSPoint(x: bounds.maxX - 1, y: c.y),
            NSPoint(x: c.x, y: bounds.maxY - 1), NSPoint(x: 1, y: c.y)
        ]
        for index in 0..<4 {
            let path = NSBezierPath()
            path.move(to: c)
            path.line(to: points[index])
            path.line(to: points[(index + 1) % 4])
            path.close()
            UsageBrandColors.geminiGradient[index].setFill()
            path.fill()
        }
    }

    /// A plain code-native prompt chevron (`>`) plus a trailing cursor bar,
    /// stroked in one restrained neutral ink so it reads as "terminal", not
    /// as a copy of the X social-network mark or as one more colored logo.
    private func drawGrokMark() {
        let path = NSBezierPath()
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        let top = NSPoint(x: 3.5, y: 3.5)
        let mid = NSPoint(x: 8.5, y: bounds.midY)
        let bottom = NSPoint(x: 3.5, y: bounds.maxY - 3.5)
        path.move(to: top)
        path.line(to: mid)
        path.line(to: bottom)

        let cursor = NSBezierPath()
        cursor.lineWidth = 1.5
        cursor.lineCapStyle = .round
        cursor.move(to: NSPoint(x: 9, y: bounds.maxY - 3.5))
        cursor.line(to: NSPoint(x: 13, y: bounds.maxY - 3.5))

        GrokBrandColor.mark.setStroke()
        path.stroke()
        cursor.stroke()
    }
}

/// Quiet capsule tag ("사용 중") marking the preferred routing path. A thin
/// hairline pill in the theme's structural accent — deliberately small and
/// calm so it never reads as an alert.
private final class UsageInUseBadgeView: NSView {
    private let label: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 9, weight: .semibold)
        field.alignment = .center
        return field
    }()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Returns the width the badge needs at the standard 14pt height.
    @discardableResult
    func apply(text: String, theme: UsagePanelTheme, neutral: Bool = false) -> CGFloat {
        label.stringValue = text
        if neutral {
            // Informational tag (plan name): quiet ink, never the red accent.
            label.textColor = BKStyleTokens.secondaryInk
        } else {
            label.textColor = BKStyleTokens.signalRed
        }
        let width = ceil(label.intrinsicContentSize.width) + 12
        label.frame = NSRect(x: 0, y: 1.5, width: width, height: 12)
        needsDisplay = true
        setAccessibilityElement(true)
        setAccessibilityLabel(text)
        return width
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let accent = label.textColor ?? CCMBColors.accent
        let pill = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            xRadius: bounds.height / 2,
            yRadius: bounds.height / 2
        )
        accent.withAlphaComponent(0.08).setFill()
        pill.fill()
        accent.withAlphaComponent(0.55).setStroke()
        pill.lineWidth = 1
        pill.stroke()
    }
}

/// Section title for a labeled row group: a small icon well plus a quiet
/// heading, shared by every principal section so same-role headers keep one
/// optical scale.
private final class UsageSectionHeaderView: NSView {
    static let viewHeight: CGFloat = 21

    private let wellView = BKIconWellView()
    private let titleLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 10, weight: .semibold)
        field.textColor = CCMBColors.secondary
        field.lineBreakMode = .byClipping
        return field
    }()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(wellView)
        addSubview(titleLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(title: String, glyph: BKIconGlyph, theme: UsagePanelTheme, width: CGFloat) {
        wellView.glyph = glyph
        wellView.theme = theme
        titleLabel.stringValue = title
        titleLabel.textColor = BKStyleTokens.secondaryInk
        wellView.frame = NSRect(x: 4, y: 3, width: 15, height: 15)
        titleLabel.frame = NSRect(x: 25, y: 4, width: max(0, width - 29), height: 13)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title)
    }
}

/// One labeled bay of quota rings (`UsagePanelQuotaGroup`): its own icon-well
/// header with an optional quiet "사용 중" tag, up to two rings on the shared
/// ring grid, concise secondary detail lines, and a calm status line with at
/// most one recovery/refresh action.
private final class UsageQuotaGroupView: NSView {
    private static let headerHeight: CGFloat = 17
    private static let headerGap: CGFloat = 5
    private static let ringDiameter: CGFloat = 54
    private static let ringLineWidth: CGFloat = 5
    private static let ringGroupGap: CGFloat = 6
    private static let captionGap: CGFloat = 3
    private static let captionHeight: CGFloat = 14
    private static let detailLineHeight: CGFloat = 13
    private static let statusLineHeight: CGFloat = 15
    private static let actionHeight: CGFloat = 21
    private static let innerGap: CGFloat = 4

    private let wellView = BKIconWellView()
    private let titleLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 11.5, weight: .semibold)
        field.lineBreakMode = .byClipping
        return field
    }()
    private let contextLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 9, weight: .regular)
        field.textColor = CCMBColors.muted
        field.lineBreakMode = .byClipping
        return field
    }()
    private let badgeView = UsageInUseBadgeView()
    private let ringViews = [UsageRingView(), UsageRingView()]
    private let percentLabels: [NSTextField] = (0..<2).map { _ in
        let field = NSTextField(labelWithString: "")
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        field.alignment = .center
        field.textColor = CCMBColors.secondary
        return field
    }
    private let captionLabels: [NSTextField] = (0..<2).map { _ in
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 10, weight: .medium)
        field.textColor = CCMBColors.secondary
        field.alignment = .center
        field.lineBreakMode = .byClipping
        return field
    }
    private let detailLabel: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 9.5)
        field.textColor = CCMBColors.secondary
        return field
    }()
    private let statusLabel: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 10, weight: .medium)
        return field
    }()
    private let actionButton: RolloverButton = {
        let button = RolloverButton(title: "", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 10.5)
        button.setAccessibilityRole(.button)
        return button
    }()
    private var actionHandler: (() -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(wellView)
        addSubview(titleLabel)
        addSubview(contextLabel)
        addSubview(badgeView)
        ringViews.forEach(addSubview)
        percentLabels.forEach(addSubview)
        captionLabels.forEach(addSubview)
        addSubview(detailLabel)
        addSubview(statusLabel)
        addSubview(actionButton)
        actionButton.target = self
        actionButton.action = #selector(performAction)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func performAction() {
        actionHandler?()
    }

    /// Lays the group out for the given width and returns its height.
    @discardableResult
    func apply(_ group: UsagePanelQuotaGroup, width: CGFloat, theme: UsagePanelTheme) -> CGFloat {
        wellView.glyph = group.glyph
        wellView.theme = theme
        titleLabel.stringValue = group.title
        titleLabel.textColor = BKStyleTokens.charcoalInk
        contextLabel.stringValue = group.contextLabel ?? ""
        contextLabel.isHidden = group.contextLabel == nil
        contextLabel.textColor = BKStyleTokens.mutedInk
        detailLabel.textColor = BKStyleTokens.secondaryInk

        var y: CGFloat = 0
        wellView.frame = NSRect(x: 0, y: y + 1, width: 15, height: 15)
        let badgeWidth: CGFloat
        if let badgeText = group.badgeText {
            badgeView.isHidden = false
            badgeWidth = badgeView.apply(text: badgeText, theme: theme)
            badgeView.frame = NSRect(x: width - badgeWidth, y: y + 1, width: badgeWidth, height: 15)
        } else {
            badgeView.isHidden = true
            badgeWidth = 0
        }
        let badgeReservation = badgeWidth > 0 ? badgeWidth + 6 : 0
        let titleAvailableWidth = max(0, width - 21 - badgeReservation)
        let titleWidth = min(ceil(titleLabel.intrinsicContentSize.width) + 8, titleAvailableWidth)
        titleLabel.frame = NSRect(x: 21, y: y + 1, width: titleWidth, height: 14)
        var trailingX = 21 + titleWidth + 4
        if group.contextLabel != nil {
            let contextWidth = min(
                ceil(contextLabel.intrinsicContentSize.width) + 6,
                max(0, width - trailingX - badgeReservation)
            )
            contextLabel.frame = NSRect(x: trailingX, y: y + 4, width: contextWidth, height: 11)
            trailingX += contextWidth + 4
        }
        y += Self.headerHeight

        let quotas = Array(group.quotas.prefix(2))
        if quotas.isEmpty {
            for index in 0..<2 {
                ringViews[index].isHidden = true
                percentLabels[index].isHidden = true
                captionLabels[index].isHidden = true
            }
        } else {
            y += Self.headerGap
            let slotCount = CGFloat(quotas.count)
            let groupWidth = (width - Self.ringGroupGap * (slotCount - 1)) / slotCount
            for index in 0..<2 {
                guard index < quotas.count else {
                    ringViews[index].isHidden = true
                    percentLabels[index].isHidden = true
                    captionLabels[index].isHidden = true
                    continue
                }
                let quota = quotas[index]
                let ring = ringViews[index]
                let percentLabel = percentLabels[index]
                let captionLabel = captionLabels[index]
                ring.isHidden = false
                percentLabel.isHidden = false
                captionLabel.isHidden = false
                ring.lineWidth = Self.ringLineWidth
                ring.progressColor = quota.color
                ring.trackColor = quota.fraction <= 0
                    ? quota.color.withAlphaComponent(0.55)
                    : quota.color.withAlphaComponent(0.18)
                ring.fraction = quota.fraction
                ring.gradientColors = index < group.quotaGradients.count ? group.quotaGradients[index] : nil
                percentLabel.stringValue = quota.percentText
                percentLabel.font = .monospacedDigitSystemFont(
                    ofSize: quota.percentText.count >= 4 ? 11 : 13,
                    weight: .regular
                )
                percentLabel.textColor = BKStyleTokens.bodyInk
                captionLabel.stringValue = quota.caption
                captionLabel.textColor = BKStyleTokens.secondaryInk
                ring.setAccessibilityElement(true)
                ring.setAccessibilityLabel("\(group.title) \(quota.caption)")
                ring.setAccessibilityValue(quota.accessibilityValue)

                let slotX = CGFloat(index) * (groupWidth + Self.ringGroupGap)
                let ringX = slotX + (groupWidth - Self.ringDiameter) / 2
                ring.frame = NSRect(x: ringX, y: y, width: Self.ringDiameter, height: Self.ringDiameter)
                percentLabel.frame = NSRect(
                    x: ringX,
                    y: y + (Self.ringDiameter - 16) / 2,
                    width: Self.ringDiameter,
                    height: 16
                )
                captionLabel.frame = NSRect(
                    x: slotX,
                    y: y + Self.ringDiameter + Self.captionGap,
                    width: groupWidth,
                    height: Self.captionHeight
                )
            }
            y += Self.ringDiameter + Self.captionGap + Self.captionHeight
        }

        if group.detailLines.isEmpty {
            detailLabel.isHidden = true
        } else {
            detailLabel.isHidden = false
            detailLabel.stringValue = group.detailLines.joined(separator: "\n")
            y += Self.innerGap
            let detailHeight = CGFloat(group.detailLines.count) * Self.detailLineHeight
            detailLabel.frame = NSRect(x: 4, y: y, width: max(0, width - 8), height: detailHeight)
            y += detailHeight
        }

        if let statusLine = group.statusLine {
            statusLabel.isHidden = false
            statusLabel.stringValue = statusLine
            statusLabel.textColor = group.statusColor
            y += Self.innerGap
            statusLabel.frame = NSRect(x: 4, y: y, width: max(0, width - 8), height: Self.statusLineHeight)
            y += Self.statusLineHeight
        } else {
            statusLabel.isHidden = true
        }

        if let action = group.action {
            actionButton.isHidden = false
            actionButton.title = action.title
            actionButton.setAccessibilityLabel(action.accessibilityLabel)
            actionHandler = action.handler
            y += Self.innerGap
            actionButton.frame = NSRect(x: 4, y: y, width: max(0, width - 8), height: Self.actionHeight)
            y += Self.actionHeight
        } else {
            actionButton.isHidden = true
            actionHandler = nil
        }

        var accessibilityParts: [String] = [group.title]
        if let contextLabel = group.contextLabel { accessibilityParts.append(contextLabel) }
        if let badgeText = group.badgeText { accessibilityParts.append(badgeText) }
        accessibilityParts.append(contentsOf: quotas.map(\.accessibilityValue))
        accessibilityParts.append(contentsOf: group.detailLines)
        if let statusLine = group.statusLine { accessibilityParts.append(statusLine) }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(accessibilityParts.joined(separator: ", "))
        return y
    }
}

/// One column of the panel: a title, an optional primary quota ring, a
/// stack of metric rows, and an aligned account/refresh footer.
/// One extra ring + percent + caption cell, laid out like the plain ring
/// row's cells.
private final class UsageSupplementalQuotaView: NSView {
    private let ringView = UsageRingView()
    private let percentLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        field.alignment = .center
        return field
    }()
    private let captionLabel: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 10, weight: .medium)
        field.lineBreakMode = .byClipping
        field.alignment = .center
        return field
    }()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(ringView)
        addSubview(percentLabel)
        addSubview(captionLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(
        _ quota: UsagePanelQuota,
        width: CGFloat,
        diameter: CGFloat,
        lineWidth: CGFloat,
        captionGap: CGFloat,
        captionHeight: CGFloat,
        theme: UsagePanelTheme
    ) {
        ringView.progressColor = quota.color
        ringView.trackColor = quota.fraction <= 0
            ? quota.color.withAlphaComponent(0.55)
            : quota.color.withAlphaComponent(0.18)
        ringView.fraction = quota.fraction
        ringView.lineWidth = lineWidth
        ringView.setAccessibilityElement(true)
        ringView.setAccessibilityLabel(quota.caption)
        ringView.setAccessibilityValue(quota.accessibilityValue)
        percentLabel.stringValue = quota.percentText
        percentLabel.textColor = BKStyleTokens.bodyInk
        captionLabel.stringValue = quota.caption
        captionLabel.textColor = BKStyleTokens.secondaryInk
        let ringX = (width - diameter) / 2
        ringView.frame = NSRect(x: ringX, y: 0, width: diameter, height: diameter)
        percentLabel.frame = NSRect(x: ringX, y: (diameter - 16) / 2, width: diameter, height: 16)
        captionLabel.frame = NSRect(x: 0, y: diameter + captionGap, width: width, height: captionHeight)
    }
}

/// Short thin horizontal progress bar replacing bulky radial ring gauges.
final class UsageHorizontalMeterView: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var barColor: NSColor = BKStyleTokens.barGreen { didSet { needsDisplay = true } }
    var trackColor: NSColor = BKStyleTokens.barTrack { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let radius = bounds.height / 2
        let trackPath = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        trackColor.setFill()
        trackPath.fill()

        let clamped = min(max(fraction, 0), 1)
        guard clamped > 0 else { return }
        let fillWidth = max(bounds.height, bounds.width * CGFloat(clamped))
        let fillRect = NSRect(x: bounds.minX, y: bounds.minY, width: fillWidth, height: bounds.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
        barColor.setFill()
        fillPath.fill()
        CCMBColors.strokeBarEdge(fillPath)
    }
}

/// Capacity block shared by every provider row: the REMAINING percent is the
/// headline, the actual used percent (100 − remaining) sits beside it, and the
/// bar underneath fills with what has been USED. The reset cue is a compact
/// "초기화" time on the title line; full text stays in the tooltip.
private final class CapacityBlockView: NSView {
    static let height: CGFloat = 46

    private let titleLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 11, weight: .medium)
        field.lineBreakMode = .byTruncatingTail
        return field
    }()
    private let resetLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 10.5, weight: .regular)
        field.alignment = .right
        field.lineBreakMode = .byTruncatingHead
        return field
    }()
    private let remainingLabel: NSTextField = {
        let field = NSTextField(labelWithString: "—")
        field.font = .monospacedDigitSystemFont(ofSize: 19, weight: .bold)
        field.lineBreakMode = .byClipping
        return field
    }()
    private let remainingCaption: NSTextField = {
        let field = NSTextField(labelWithString: "남음")
        field.font = .systemFont(ofSize: 11, weight: .regular)
        return field
    }()
    private let usedLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        field.alignment = .right
        return field
    }()
    private let meter = UsageHorizontalMeterView()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        [titleLabel, resetLabel, remainingLabel, remainingCaption, usedLabel, meter].forEach(addSubview)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Numeric value of a "84%" style text; `nil` for "—" and other words.
    private static func percentValue(_ text: String) -> Double? {
        let digits = text.filter { $0.isNumber || $0 == "." }
        return text.contains(where: \.isNumber) ? Double(digits) : nil
    }

    private static func percentText(_ value: Double) -> String {
        value.rounded() == value ? String(format: "%.0f%%", value) : String(format: "%.1f%%", value)
    }

    /// `remainingText` is the measured remaining percent ("84%"); the used
    /// percent is derived from it and an unknown value stays "—", never 0.
    func apply(
        title: String,
        remainingText: String,
        reset: String,
        color: NSColor,
        width: CGFloat,
        theme: UsagePanelTheme
    ) {
        let primary = BKStyleTokens.bodyInk
        let secondary = BKStyleTokens.secondaryInk
        let remaining = Self.percentValue(remainingText).map { min(max($0, 0), 100) }
        let isLow = remaining.map { $0 <= 15 && $0 > 0 } ?? false

        titleLabel.stringValue = title
        titleLabel.textColor = secondary
        resetLabel.stringValue = reset.isEmpty || reset == "정보 없음" ? "" : "초기화 \(reset)"
        resetLabel.textColor = secondary
        resetLabel.toolTip = resetLabel.stringValue.isEmpty ? nil : "\(title) 한도가 \(reset)에 초기화됩니다"

        remainingLabel.stringValue = remaining.map { (isLow ? "⚠ " : "") + Self.percentText($0) } ?? "—"
        remainingLabel.textColor = isLow ? BKStyleTokens.barLow : primary
        remainingCaption.textColor = secondary
        remainingCaption.isHidden = remaining == nil

        let used = remaining.map { 100 - $0 }
        usedLabel.stringValue = used.map { "\(Self.percentText($0)) 사용" } ?? "사용 —"
        usedLabel.textColor = secondary
        meter.fraction = (used ?? 0) / 100
        meter.barColor = color
        meter.trackColor = BKStyleTokens.barTrack

        let summary = remaining.map { "\(title) 남음 \(Self.percentText($0)), 사용 \(Self.percentText(100 - $0))" }
            ?? "\(title) 정보 없음"
        toolTip = summary
        setAccessibilityElement(true)
        setAccessibilityLabel(summary)

        let resetWidth = min(max(0, width * 0.62), max(0, width - 44))
        titleLabel.frame = NSRect(x: 0, y: 0, width: max(0, width - resetWidth - 4), height: 14)
        resetLabel.frame = NSRect(x: width - resetWidth, y: 0, width: resetWidth, height: 14)
        let headline = remainingLabel.attributedStringValue.size().width.rounded(.up) + 2
        remainingLabel.frame = NSRect(x: 0, y: 14, width: headline, height: 23)
        remainingCaption.frame = NSRect(x: headline + 2, y: 21, width: 30, height: 15)
        let usedX = headline + 34
        usedLabel.frame = NSRect(x: usedX, y: 21, width: max(0, width - usedX), height: 15)
        meter.frame = NSRect(x: 0, y: 39, width: width, height: 6)
    }
}

/// One Gemini account: its identity color + name, then the session and weekly
/// capacity blocks side by side. Email, plan and freshness stay in the tooltip.
private final class GeminiAccountRowView: NSView {
    static let height: CGFloat = 50

    private let dotView = NSView()
    private let titleLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 12, weight: .semibold)
        field.lineBreakMode = .byClipping
        return field
    }()
    private let sessionBlock = CapacityBlockView()
    private let weekBlock = CapacityBlockView()
    private let dividerLine = NSView()

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        [dotView, titleLabel, sessionBlock, weekBlock, dividerLine].forEach(addSubview)
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4
        dividerLine.wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(
        accountTitle: String,
        identityTip: String,
        color: NSColor,
        sessionPercent: String,
        sessionReset: String,
        weekPercent: String,
        weekReset: String,
        width: CGFloat,
        theme: UsagePanelTheme,
        showsDivider: Bool
    ) {
        titleLabel.stringValue = accountTitle
        titleLabel.textColor = BKStyleTokens.charcoalInk
        dotView.layer?.backgroundColor = color.cgColor
        dotView.layer?.borderWidth = CCMBColors.tokens.barEdgeAlpha > 0 ? 0.5 : 0
        dotView.layer?.borderColor = CCMBColors.ink.withAlphaComponent(CGFloat(CCMBColors.tokens.barEdgeAlpha)).cgColor
        for view in [dotView, titleLabel] { view.toolTip = identityTip.isEmpty ? nil : identityTip }
        dotView.setAccessibilityElement(false)
        titleLabel.setAccessibilityLabel("\(accountTitle) 계정")

        let identityWidth: CGFloat = 62
        let gap: CGFloat = 12
        let blockWidth = max(60, (width - identityWidth - gap * 2) / 2)
        let blockX = identityWidth + gap
        sessionBlock.apply(title: "세션", remainingText: sessionPercent, reset: sessionReset,
                           color: color, width: blockWidth, theme: theme)
        weekBlock.apply(title: "주간", remainingText: weekPercent, reset: weekReset,
                        color: color, width: blockWidth, theme: theme)

        dotView.frame = NSRect(x: 0, y: 5, width: 8, height: 8)
        titleLabel.frame = NSRect(x: 12, y: 1, width: identityWidth - 12, height: 16)
        sessionBlock.frame = NSRect(x: blockX, y: 0, width: blockWidth, height: CapacityBlockView.height)
        weekBlock.frame = NSRect(x: blockX + blockWidth + gap, y: 0, width: blockWidth, height: CapacityBlockView.height)

        dividerLine.isHidden = !showsDivider
        dividerLine.layer?.backgroundColor = BKStyleTokens.chromeLine.withAlphaComponent(0.35).cgColor
        dividerLine.frame = NSRect(x: 0, y: Self.height - 2, width: width, height: 1)
    }
}

/// One provider column in the compact 3-provider dashboard
private final class UsageColumnView: NSView {
    private static let titleHeight: CGFloat = 18
    private static let titleGap: CGFloat = 6
    private static let statusTopGap: CGFloat = 6
    private static let statusLineHeight: CGFloat = 14

    private let titleLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 13, weight: .semibold)
        return field
    }()
    private let titleMarkView = ProviderTitleMarkView()
    private let badgeView = UsageInUseBadgeView()

    // Codex views
    private let codexBlock = CapacityBlockView()
    private let codexCreditsLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 11, weight: .regular)
        field.lineBreakMode = .byTruncatingTail
        return field
    }()

    // Claude views
    private let claudeSessionBlock = CapacityBlockView()
    private let claudeFableBlock = CapacityBlockView()
    private let claudeWeekBlock = CapacityBlockView()

    // Gemini views (3 compact account rows)
    private let geminiRow0 = GeminiAccountRowView()
    private let geminiRow1 = GeminiAccountRowView()

    // Footers
    private let accountLabel: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 10)
        field.textColor = CCMBColors.secondary
        field.lineBreakMode = .byTruncatingMiddle
        return field
    }()
    private let refreshLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 10)
        field.textColor = CCMBColors.secondary
        field.lineBreakMode = .byClipping
        return field
    }()
    private let statusLabel: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 10.5, weight: .medium)
        return field
    }()

    private var accountLineCount = 0
    private var hasRefreshLine = false
    private var statusLineCount = 0
    /// Wide cards put the account on the left and the refresh age on the
    /// right of one line instead of two.
    private var sharesAccountRefreshLine = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(titleMarkView)
        addSubview(titleLabel)
        addSubview(badgeView)

        addSubview(codexBlock)
        addSubview(codexCreditsLabel)

        addSubview(claudeSessionBlock)
        addSubview(claudeFableBlock)
        addSubview(claudeWeekBlock)

        addSubview(geminiRow0)
        addSubview(geminiRow1)

        addSubview(accountLabel)
        addSubview(refreshLabel)
        addSubview(statusLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @discardableResult
    func apply(_ column: UsagePanelColumn, width: CGFloat, theme: UsagePanelTheme) -> CGFloat {
        titleLabel.stringValue = column.title
        titleLabel.textColor = BKStyleTokens.charcoalInk
        accountLabel.textColor = BKStyleTokens.secondaryInk
        refreshLabel.textColor = BKStyleTokens.mutedInk

        titleMarkView.style = ProviderTitleMarkView.Style(providerTitle: column.title)
        titleMarkView.frame = NSRect(x: 2, y: 2, width: 14, height: 14)
        titleLabel.frame = NSRect(x: 22, y: 0, width: 70, height: Self.titleHeight)

        let isGemini = column.title.contains("Gemini")
        let isClaude = column.title.contains("Claude")

        // Plan badges, e-mail and refresh age are not capacity: they stay in
        // tooltips (account label) instead of taking card space.
        badgeView.isHidden = true

        let accountTip = column.accountLines.joined(separator: "\n")
        let refreshTip = column.refreshLine ?? ""
        let providerTip = [accountTip, refreshTip].filter { !$0.isEmpty }.joined(separator: "\n")
        titleLabel.toolTip = providerTip.isEmpty ? nil : providerTip
        titleMarkView.toolTip = titleLabel.toolTip

        var y: CGFloat = Self.titleHeight + Self.titleGap

        // Hide all provider groups first
        codexBlock.isHidden = true
        codexCreditsLabel.isHidden = true
        claudeSessionBlock.isHidden = true
        claudeFableBlock.isHidden = true
        claudeWeekBlock.isHidden = true
        geminiRow0.isHidden = true
        geminiRow1.isHidden = true

        if isGemini {
            geminiRow0.isHidden = false
            geminiRow1.isHidden = false

            let freshness = Self.geminiFreshness(from: column.refreshLine)
            let rowHeight = GeminiAccountRowView.height
            func tip(_ title: String, _ line: String?, _ plan: String?) -> String {
                [title, line, plan, freshness[title].map { "업데이트 \($0)" }]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            }
            func resetValue(_ keys: [String]) -> String {
                column.allRows.first(where: { row in keys.contains(where: { row.label.contains($0) }) })?.value ?? ""
            }

            geminiRow0.apply(
                accountTitle: "본계정",
                identityTip: tip("본계정", column.accountLines.first(where: { $0.contains("본") }) ?? column.accountLines.first,
                                 column.allRows.first(where: { $0.label == "본 요금제" })?.value),
                color: UsageBrandColors.geminiMainAccount,
                sessionPercent: column.quota?.percentText ?? "—",
                sessionReset: resetValue(["본 세션", "C세션 초기화"]),
                weekPercent: column.secondaryQuota?.percentText ?? "—",
                weekReset: resetValue(["본 주간", "C주간 초기화"]),
                width: width,
                theme: theme,
                showsDivider: true
            )
            geminiRow0.frame = NSRect(x: 0, y: y, width: width, height: rowHeight)
            y += rowHeight

            geminiRow1.apply(
                accountTitle: "부계정",
                identityTip: tip("부계정", column.accountLines.first(where: { $0.contains("부") }) ?? (column.accountLines.count > 1 ? column.accountLines[1] : nil), nil),
                color: UsageBrandColors.geminiSecondAccount,
                sessionPercent: column.tertiaryQuota?.percentText ?? "—",
                sessionReset: resetValue(["부 세션", "O세션 초기화"]),
                weekPercent: column.quaternaryQuota?.percentText ?? "—",
                weekReset: resetValue(["부 주간", "O주간 초기화"]),
                width: width,
                theme: theme,
                showsDivider: false
            )
            geminiRow1.frame = NSRect(x: 0, y: y, width: width, height: rowHeight)
            y += rowHeight

        } else if isClaude {
            claudeSessionBlock.isHidden = false
            claudeWeekBlock.isHidden = false

            let hasFable = column.tertiaryQuota != nil
            claudeFableBlock.isHidden = !hasFable

            // The card lays the 세션 / Fable / 주간 capacity side by side.
            let blockCount = hasFable ? 3 : 2
            let blockGap: CGFloat = 12
            let blockWidth = (width - blockGap * CGFloat(blockCount - 1)) / CGFloat(blockCount)
            var blockX: CGFloat = 0
            let height = CapacityBlockView.height

            let sessionReset = column.allRows.first(where: { $0.label.contains("세션 초기화") })?.value ?? ""
            claudeSessionBlock.apply(
                title: "세션",
                remainingText: column.quota?.percentText ?? "—",
                reset: sessionReset,
                color: UsageBrandColors.claude,
                width: blockWidth,
                theme: theme
            )
            claudeSessionBlock.frame = NSRect(x: blockX, y: y, width: blockWidth, height: height)
            blockX += blockWidth + blockGap

            if hasFable {
                let fableReset = column.allRows.first(where: { $0.label.contains("Fable 초기화") })?.value ?? ""
                claudeFableBlock.apply(
                    title: "Fable",
                    remainingText: column.secondaryQuota?.percentText ?? "—",
                    reset: fableReset,
                    color: UsageBrandColors.claudeFable,
                    width: blockWidth,
                    theme: theme
                )
                claudeFableBlock.frame = NSRect(x: blockX, y: y, width: blockWidth, height: height)
                blockX += blockWidth + blockGap
            }

            let weekQuota = column.tertiaryQuota ?? column.secondaryQuota
            let weekReset = column.allRows.first(where: { $0.label.contains("주간 초기화") })?.value ?? ""
            claudeWeekBlock.apply(
                title: "주간",
                remainingText: weekQuota?.percentText ?? "—",
                reset: weekReset,
                color: UsageBrandColors.claudeWeekly,
                width: blockWidth,
                theme: theme
            )
            claudeWeekBlock.frame = NSRect(x: blockX, y: y, width: blockWidth, height: height)
            y += height + 2

        } else {
            // Codex
            codexBlock.isHidden = false
            let weekReset = column.allRows.first(where: { $0.label.contains("주간 초기화") })?.value ?? ""
            codexBlock.apply(
                title: column.quota?.caption.replacingOccurrences(of: " 남음", with: "") ?? "주간",
                remainingText: column.quota?.percentText ?? "—",
                reset: weekReset,
                color: UsageBrandColors.codex,
                width: width,
                theme: theme
            )
            codexBlock.frame = NSRect(x: 0, y: y, width: width, height: CapacityBlockView.height)
            y += CapacityBlockView.height + 2

            // Credit balance is core usage; the reset-voucher detail lives in
            // the tooltip only.
            let creditRow = column.allRows.first(where: { $0.label.contains("남은 크레딧") })
            let resetCreditRow = column.allRows.first(where: { $0.label == "초기화" })
            if let creditRow {
                codexCreditsLabel.isHidden = false
                codexCreditsLabel.stringValue = "\(creditRow.label): \(Self.groupedCredit(creditRow.value))"
                codexCreditsLabel.toolTip = [codexCreditsLabel.stringValue,
                                             resetCreditRow.map { "초기화권 \($0.value)" },
                                             resetCreditRow?.detail]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                codexCreditsLabel.textColor = BKStyleTokens.secondaryInk
                codexCreditsLabel.frame = NSRect(x: 0, y: y, width: width, height: 16)
                y += 18
            }
        }

        // Footer lines. Full identity/status text stays available as tooltips
        // while the visible lines stay short and single-purpose.
        let footerTextWidth = max(1, width - 8)
        let accountDisplayLines: [String] = []
        accountLabel.stringValue = ""
        accountLineCount = accountDisplayLines.count
        accountLabel.isHidden = true
        // Gemini shows each account's own freshness inside its row.
        let showsFooterRefresh = false
        hasRefreshLine = showsFooterRefresh
        sharesAccountRefreshLine = width >= 300 && accountLineCount <= 1 && showsFooterRefresh
        refreshLabel.alignment = sharesAccountRefreshLine ? .right : .left
        refreshLabel.stringValue = showsFooterRefresh ? (column.refreshLine ?? "") : ""
        refreshLabel.toolTip = refreshLabel.stringValue.isEmpty ? nil : refreshLabel.stringValue
        refreshLabel.isHidden = !showsFooterRefresh
        statusLabel.stringValue = column.statusLines.joined(separator: "\n")
        statusLabel.textColor = column.statusColor
        statusLabel.toolTip = column.statusLines.isEmpty ? nil : column.statusLines.joined(separator: "\n")
        statusLabel.isHidden = column.statusLines.isEmpty
        let statusTextHeight = statusLabel.cell?.cellSize(forBounds:
            NSRect(x: 0, y: 0, width: footerTextWidth, height: .greatestFiniteMagnitude)).height ?? 0
        statusLineCount = column.statusLines.isEmpty ? 0 : max(column.statusLines.count,
            Int(ceil(statusTextHeight / Self.statusLineHeight)))

        setAccessibilityElement(true)
        setAccessibilityLabel("\(column.title) 사용량")
        return y
    }

    private static let geminiRowHeight: CGFloat = 40

    /// Splits the Gemini refresh line ("본계정 4초 전 · 부계정 17초 전 · …")
    /// into per-account freshness keyed by the account prefix. Empty when the
    /// line does not use account prefixes (local CLI/online "C … · O …" form).
    private static func geminiFreshness(from refreshLine: String?) -> [String: String] {
        guard let refreshLine else { return [:] }
        var result: [String: String] = [:]
        for part in refreshLine.components(separatedBy: " · ") {
            for prefix in ["본계정", "부계정", "세 번째 계정"] where part.hasPrefix(prefix + " ") {
                result[prefix] = String(part.dropFirst(prefix.count + 1))
            }
        }
        return result
    }

    /// Footer account text without the "계정 " lead-in (the value is already
    /// recognisable as an identity); the full line stays in the tooltip.
    private static func shortAccountLine(_ line: String) -> String {
        guard line.hasPrefix("계정 "), line != "계정 정보 없음" else { return line }
        return String(line.dropFirst(3))
    }

    /// Adds thousands separators to a numeric credit string while keeping its
    /// own decimal digits; non-numeric text ("무제한", "정보 없음") passes through.
    private static func groupedCredit(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let number = Double(trimmed) else { return text }
        let decimals = trimmed.contains(".") ? 2 : 0
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.minimumFractionDigits = decimals
        formatter.maximumFractionDigits = decimals
        return formatter.string(from: NSNumber(value: number)) ?? text
    }

    private static func extractSnippet(from text: String?, defaultLabel: String) -> String {
        guard let text, !text.isEmpty else { return defaultLabel }
        var cleaned = text
        for prefix in ["본계정 ", "부계정 ", "세 번째 계정 ", "세 번째 ", "계정 "] {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                break
            }
        }
        if cleaned.lowercased().hasSuffix("@gmail.com") {
            cleaned = String(cleaned.dropLast(10))
        }
        return cleaned.isEmpty ? defaultLabel : cleaned
    }

    func footerCapacities() -> (account: Int, refresh: Int, status: Int) {
        if sharesAccountRefreshLine { return (1, 0, statusLineCount) }
        return (accountLineCount, hasRefreshLine ? 1 : 0, statusLineCount)
    }

    func footerHeight(accountCapacity: Int, refreshCapacity: Int, statusCapacity: Int) -> CGFloat {
        let lineCount = accountCapacity + refreshCapacity + statusCapacity
        return lineCount == 0 ? 0 : Self.statusTopGap + CGFloat(lineCount) * Self.statusLineHeight
    }

    func layoutFooter(
        top: CGFloat,
        width: CGFloat,
        accountCapacity: Int,
        refreshCapacity: Int,
        statusCapacity: Int
    ) {
        guard accountCapacity + refreshCapacity + statusCapacity > 0 else { return }
        var y = top + Self.statusTopGap
        let textInset: CGFloat = 4
        let textWidth = max(0, width - textInset * 2)
        let accountHeight = CGFloat(accountLineCount) * Self.statusLineHeight
        let accountOffset = CGFloat(max(0, accountCapacity - accountLineCount)) * Self.statusLineHeight
        if sharesAccountRefreshLine {
            let accountWidth = (textWidth * 0.58).rounded()
            accountLabel.frame = NSRect(x: textInset, y: y, width: accountWidth, height: Self.statusLineHeight)
            refreshLabel.frame = NSRect(
                x: textInset + accountWidth + 6,
                y: y,
                width: max(0, textWidth - accountWidth - 6),
                height: Self.statusLineHeight
            )
            y += Self.statusLineHeight
            statusLabel.frame = NSRect(
                x: textInset,
                y: y,
                width: textWidth,
                height: CGFloat(statusLineCount) * Self.statusLineHeight
            )
            return
        }
        accountLabel.frame = NSRect(x: textInset, y: y + accountOffset, width: textWidth, height: accountHeight)
        y += CGFloat(accountCapacity) * Self.statusLineHeight
        refreshLabel.frame = NSRect(x: textInset, y: y, width: textWidth, height: hasRefreshLine ? Self.statusLineHeight : 0)
        y += CGFloat(refreshCapacity) * Self.statusLineHeight
        let statusHeight = CGFloat(statusLineCount) * Self.statusLineHeight
        statusLabel.frame = NSRect(x: textInset, y: y, width: textWidth, height: statusHeight)
    }
}

/// Shared column geometry for every fixed-width row in the usage menu
/// (the split panel itself, the history chart, and the usage-page buttons)
/// so their three columns and two dividers always land at the same x
/// positions and the menu reads as one object end to end.
enum UsagePanelLayout {
    /// Widths of the three cells in the lower control rows. The provider
    /// summary and the trend chart use the full `contentWidth` instead.
    static let columnWidths: [CGFloat] = [124, 124, 160]
    static func columnWidth(for index: Int) -> CGFloat {
        guard index >= 0 && index < columnWidths.count else { return 150 }
        return columnWidths[index]
    }
    static var columnWidth: CGFloat { columnWidths[0] }
    static let columnGap: CGFloat = 8
    static let sidePadding: CGFloat = 8
    static let controlRowHeight: CGFloat = 28
    static let controlVerticalInset: CGFloat = 2
    static let columnCount = 3
    static let viewWidth: CGFloat = sidePadding * 2 + columnWidths.reduce(0, +) + columnGap * CGFloat(columnCount - 1)
    static let contentWidth: CGFloat = viewWidth - sidePadding * 2

    /// Leading x of each provider column, left to right.
    static let columnX: [CGFloat] = {
        var xs: [CGFloat] = []
        var cur = sidePadding
        for w in columnWidths {
            xs.append(cur)
            cur += w + columnGap
        }
        return xs
    }()

    /// x of the hairline divider between column `index` and `index + 1`.
    static func dividerX(after index: Int) -> CGFloat {
        columnX[index] + columnWidths[index] + columnGap / 2
    }
}

/// Rounded button painted with the shared palette, with a deliberately quiet rollover. Custom views in
/// an `NSMenu` do not always receive AppKit's usual hover treatment, so the
/// surface changes only while the pointer is over an enabled button.
@MainActor
class RolloverButton: NSButton {
    private var hoverTrackingArea: NSTrackingArea?
    private var isHovering = false { didSet { needsDisplay = true } }
    /// Brand color the title takes only while the pointer is over the button — used by
    /// controls that should read as quiet until rollover names their brand.
    var hoverTintColor: NSColor?
    /// Brand color the title always carries (refresh cadence controls).
    var restingTitleColor: NSColor? { didSet { needsDisplay = true } }
    /// Theme selector in dark themes: the current selection carries the accent.
    var usesAccentTitle = false { didSet { needsDisplay = true } }

    /// Enabled buttons always read at full strength; only a truly disabled
    /// button is dimmed.
    private var restingAlpha: CGFloat { isEnabled ? 1 : 0.5 }

    override var isEnabled: Bool {
        didSet { alphaValue = restingAlpha }
    }

    override var wantsUpdateLayer: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, hoverTrackingArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        alphaValue = restingAlpha
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        alphaValue = 1
        isHovering = true
    }

    override func mouseExited(with event: NSEvent) {
        alphaValue = restingAlpha
        isHovering = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let palette = BKStyleTokens.currentPalette
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
        (isHighlighted ? palette.accentSoft : (isHovering ? palette.surface2 : palette.surface)).setFill()
        box.fill()
        (isHovering ? palette.accent : palette.border2).setStroke()
        box.lineWidth = 1
        box.stroke()

        let color: NSColor
        if isHovering, let hoverTintColor {
            color = CCMBColors.series(hoverTintColor)
        } else if let restingTitleColor {
            color = CCMBColors.series(restingTitleColor)
        } else {
            color = usesAccentTitle ? palette.accentStrong : palette.text
        }

        if imagePosition == .imageOnly, let image {
            let tinted = image.withSymbolConfiguration(.init(paletteColors: [color])) ?? image
            let size = tinted.size
            tinted.draw(
                in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                           width: size.width, height: size.height),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil
            )
            return
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let text = NSAttributedString(string: title, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: color,
            .paragraphStyle: style
        ])
        let height = ceil(text.size().height)
        text.draw(
            with: NSRect(x: 4, y: bounds.midY - height / 2, width: max(0, bounds.width - 8), height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )
    }
}

/// Background-only translucent surface shared by the popup and pinned usage
/// panels. Content always lives in sibling views layered on top rather than
/// as subviews of this one, so fading its `alphaValue` never touches text,
/// charts, or buttons — only the material behind them.
@MainActor
final class PanelBackgroundView: NSVisualEffectView {
    /// Dark charcoal wash used by BK Style so the window chrome matches the
    /// enamel cards instead of inheriting the pale system popover material.
    /// It lives inside this view, so `setOpacity` fades it with the material.
    private let bkTintView = NSView()
    let rimView = PanelRimView(frame: .zero)

    init(blendingMode: NSVisualEffectView.BlendingMode) {
        super.init(frame: .zero)
        material = .popover
        self.blendingMode = blendingMode
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        autoresizingMask = [.width, .height]
        bkTintView.frame = bounds
        bkTintView.autoresizingMask = [.width, .height]
        bkTintView.wantsLayer = true
        bkTintView.isHidden = true
        addSubview(bkTintView)
    }

    func applyTheme(_ theme: UsagePanelTheme) {
        appearance = theme.isDark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        material = theme.isDark ? .hudWindow : .popover
        bkTintView.isHidden = false
        let palette = theme.palette
        bkTintView.layer?.backgroundColor = palette.bg.cgColor
        // Window rim: cyan under Jarvis, crimson under Ultron; none for the light themes.
        // Drawn by `rimView` so it stacks above the opaque dashboard body.
        rimView.layer?.borderWidth = theme.isDark ? 1 : 0
        rimView.layer?.borderColor = theme.isDark ? palette.border2.cgColor : nil
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setOpacity(_ opacity: Double) {
        alphaValue = CGFloat(UsageCore.normalizedPanelOpacity(opacity))
        rimView.alphaValue = alphaValue
    }
}

/// Transparent, click-through outline layered above all panel content.
@MainActor
final class PanelRimView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Narrow vertical summary — Codex, Claude, then Gemini, one full-width card
/// each — hosted as the `view` of a single NSMenuItem. Grok data is still
/// collected in `UsagePanelModel.grok` but is not rendered while its card is
/// hidden.
@MainActor
final class SplitUsagePanelView: NSView {
    private let topPadding: CGFloat = 8
    private let bottomPadding: CGFloat = 8
    private let cardGap: CGFloat = 8
    private let cardInset: CGFloat = 10

    private let codexColumnView = UsageColumnView()
    private let claudeColumnView = UsageColumnView()
    private let geminiColumnView = UsageColumnView()
    private let exaoneCardView = CompactExaoneCardView()

    override var isFlipped: Bool { true }

    /// Theme and card frames captured at apply time so `draw(_:)` can paint
    /// the cards behind the provider content.
    private var appliedTheme: UsagePanelTheme = .light
    private var cardRects: [NSRect] = []

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: UsagePanelLayout.viewWidth, height: 40))
        addSubview(codexColumnView)
        addSubview(claudeColumnView)
        addSubview(geminiColumnView)
        addSubview(exaoneCardView)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        CCMBTheme.fillMenuBackground(of: self)
        for rect in cardRects {
            BKStyleTokens.drawCard(in: rect, radius: 9)
        }
    }

    func apply(_ model: UsagePanelModel, exaone: EXAONEQuotaSnapshot? = nil) {
        let theme = UsagePanelThemeStore.current
        appliedTheme = theme
        let columnViews = [codexColumnView, claudeColumnView, geminiColumnView]
        let columns = [model.codex, model.claude, model.gemini]
        let cardWidth = UsagePanelLayout.contentWidth
        let columnWidth = cardWidth - cardInset * 2

        var y = topPadding
        cardRects = []
        for (columnView, column) in zip(columnViews, columns) {
            let bodyHeight = columnView.apply(column, width: columnWidth, theme: theme)
            let capacities = columnView.footerCapacities()
            let footerHeight = columnView.footerHeight(
                accountCapacity: capacities.account,
                refreshCapacity: capacities.refresh,
                statusCapacity: capacities.status
            )
            columnView.layoutFooter(
                top: bodyHeight,
                width: columnWidth,
                accountCapacity: capacities.account,
                refreshCapacity: capacities.refresh,
                statusCapacity: capacities.status
            )
            let contentHeight = max(bodyHeight + footerHeight, 1)
            let card = NSRect(x: UsagePanelLayout.sidePadding, y: y, width: cardWidth, height: contentHeight + cardInset * 2 - 2)
            cardRects.append(card)
            columnView.frame = NSRect(x: card.minX + cardInset, y: card.minY + cardInset - 1, width: columnWidth, height: contentHeight)
            y = card.maxY + cardGap
        }
        exaoneCardView.apply(snapshot: exaone)
        let exaoneHeight: CGFloat = exaoneCardView.hasNotice ? 164 : 148
        exaoneCardView.frame = NSRect(x: UsagePanelLayout.sidePadding, y: y, width: cardWidth, height: exaoneHeight)
        y += exaoneHeight + cardGap
        needsDisplay = true

        var newFrame = frame
        newFrame.size.height = y - cardGap + bottomPadding
        newFrame.size.width = UsagePanelLayout.viewWidth
        frame = newFrame

        let codexSummary = model.codex.quota?.accessibilityValue ?? model.codex.title
        let claudeSummary = model.claude.quota?.accessibilityValue ?? model.claude.title
        let geminiSummary = model.gemini.quota?.accessibilityValue ?? model.gemini.title
        let exaoneSummary = exaoneCardView.accessibilityLabel() ?? "EXAONE"
        setAccessibilityLabel("Codex, Claude, Gemini 및 EXAONE 사용량 패널")
        setAccessibilityValue("\(codexSummary), \(claudeSummary), \(geminiSummary), \(exaoneSummary)")
    }
}

/// Compact theme selector for the panel header. Pops its own explicit menu
/// the same way `IntervalControlButton` does, because popup buttons hosted
/// inside a tracking `NSMenu` are unreliable.
/// Accessible theme selector for the panel header conforming to Byungki-style interaction:
/// short click cycles light -> night -> ultron -> light (auto -> light),
/// long-press (500ms) or secondary-click/ArrowDown/Shift+F10 opens the auto/light/night/ultron menu.
@MainActor
final class ThemeControlButton: RolloverButton {
    var onSelect: ((UsagePanelTheme) -> Void)?
    private var longPressTimer: Timer?
    private var didTriggerLongPress = false
    private var mouseDownLocation: NSPoint = .zero

    func updateDisplay() {
        let theme = UsagePanelThemeStore.current
        let choice = HTTThemeCenter.shared.ccmbSelection
        title = "테마 · \(choice.displayName)"
        // Current-selection label carries the theme accent in dark themes.
        usesAccentTitle = theme.isDark
        toolTip = HTTThemeCenter.shared.status.label
        needsDisplay = true
        let next = choice.next
        let accessibleLabel = "병기스타일 테마: \(choice.displayName) (누르면 \(next.displayName), 길게 누르면 목록)"
        setAccessibilityLabel(accessibleLabel)
        setAccessibilityValue(choice.displayName)
        setAccessibilityHelp("누르면 \(next.displayName)(으)로 전환, 길게 누르면 테마 목록을 엽니다.")
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = event.locationInWindow
        didTriggerLongPress = false
        longPressTimer?.invalidate()

        longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.didTriggerLongPress = true
                self.presentThemeMenuFromButton()
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        let cur = event.locationInWindow
        let dx = cur.x - mouseDownLocation.x
        let dy = cur.y - mouseDownLocation.y
        if sqrt(dx * dx + dy * dy) > 10 {
            longPressTimer?.invalidate()
            longPressTimer = nil
        }
    }

    override func mouseUp(with event: NSEvent) {
        longPressTimer?.invalidate()
        longPressTimer = nil

        if didTriggerLongPress {
            didTriggerLongPress = false
            return
        }

        let localPoint = convert(event.locationInWindow, from: nil)
        if bounds.contains(localPoint) {
            cycleNextTheme()
        }
    }

    func cycleNextTheme() {
        choose(HTTThemeCenter.shared.ccmbSelection.next)
    }

    private func choose(_ choice: HTTThemeSelection) {
        UsagePanelThemeStore.select(choice)
        onSelect?(UsagePanelThemeStore.current)
        updateDisplay()
    }

    func presentThemeMenuFromButton() {
        guard let window else { return }
        let frameInWindow = convert(bounds, to: nil)
        let screenOrigin = window.convertToScreen(frameInWindow).origin
        let hostMenu = enclosingMenuItem?.menu
        hostMenu?.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            self?.presentThemeMenu(at: screenOrigin)
        }
    }

    private func presentThemeMenu(at screenOrigin: NSPoint) {
        let menu = NSMenu()
        let current = HTTThemeCenter.shared.ccmbSelection
        for theme in HTTThemeSelection.allCases {
            let item = NSMenuItem(title: theme.displayName, action: #selector(selectThemeMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = theme.rawValue
            item.state = theme == current ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let note = NSMenuItem(title: HTTThemeCenter.shared.status.label, action: nil, keyEquivalent: "")
        note.isEnabled = false
        menu.addItem(note)
        menu.appearance = CCMBTheme.appearance
        _ = menu.popUp(positioning: nil, at: screenOrigin, in: nil)
    }

    @objc private func selectThemeMenuItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let choice = HTTThemeSelection(rawValue: raw)
        else { return }
        choose(choice)
    }

    override func rightMouseDown(with event: NSEvent) {
        presentThemeMenuFromButton()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 /* Space */ || event.keyCode == 36 /* Return */ {
            cycleNextTheme()
        } else if event.keyCode == 125 /* ArrowDown */ || (event.modifierFlags.contains(.shift) && event.keyCode == 109 /* F10 */) {
            presentThemeMenuFromButton()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// Compact rounded pill next to the CCMB title: 실행 N 준비 N 대기 N.
@MainActor
final class TaskStatusPillView: NSView {
    private let label: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.lineBreakMode = .byTruncatingTail
        field.alignment = .center
        return field
    }()

    override var isFlipped: Bool { true }

    private(set) var display: NASTaskStatusDisplay = .hidden

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    func apply(_ newDisplay: NASTaskStatusDisplay) {
        display = newDisplay
        isHidden = newDisplay == .hidden
        let font = NSFont.systemFont(ofSize: 10, weight: .medium)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        let ink = BKStyleTokens.secondaryInk
        let result = NSMutableAttributedString()
        func plain(_ text: String, _ color: NSColor) {
            result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }
        func segment(_ name: String, _ value: Int, _ color: NSColor, last: Bool = false) {
            plain("\(name) ", ink)
            result.append(NSAttributedString(string: "\(value)", attributes: [.font: digits, .foregroundColor: color]))
            if !last { plain(" ", ink) }
        }
        var tip = ""
        switch newDisplay {
        case .hidden:
            tip = ""
        case .checking:
            plain("확인 중", ink)
            tip = "NAS 작업 상태 확인 중"
        case .unavailable:
            plain("연결 확인 필요", CCMBColors.warn)
            tip = "NAS 작업 상태를 가져오지 못했습니다. 연결 확인 필요"
        case .counts(let counts, let fetchedAt, let stale, let failed):
            let dim: CGFloat = stale || failed ? 0.55 : 1
            segment("실행", counts.running, CCMBColors.success.withAlphaComponent(dim))
            segment("준비", counts.preparing, CCMBColors.info.withAlphaComponent(dim))
            segment("대기", counts.waiting, CCMBColors.warn.withAlphaComponent(dim), last: true)
            if stale || failed {
                result.append(NSAttributedString(string: " !", attributes: [
                    .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                    .foregroundColor: CCMBColors.warn
                ]))
            }
            tip = "NAS 작업 상태 · 실행 \(counts.running) · 준비 \(counts.preparing) · 대기 \(counts.waiting)"
                + " · 가져온 시각 \(Self.timeFormatter.string(from: fetchedAt))"
            if failed { tip += " · 최근 갱신 실패(이전 값)" } else if stale { tip += " · 오래된 정보" }
        }
        label.attributedStringValue = result
        toolTip = tip.isEmpty ? nil : tip
        setAccessibilityLabel(tip.isEmpty ? nil : tip)
        needsDisplay = true
    }

    /// Natural width of the current text including pill padding.
    var preferredWidth: CGFloat {
        guard !isHidden else { return 0 }
        let textWidth = max(label.intrinsicContentSize.width, label.attributedStringValue.size().width)
        return ceil(textWidth) + 16
    }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 6, y: (bounds.height - 14) / 2, width: max(0, bounds.width - 12), height: 14)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isHidden else { return }
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        BKStyleTokens.charcoalInk.withAlphaComponent(0.07).setFill()
        path.fill()
        BKStyleTokens.charcoalInk.withAlphaComponent(0.12).setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }
}

/// Panel header shared by the status dropdown, the pinned panel, and the
/// native fallback menu: CCMB identity with its icon well, the last global
/// refresh, a compact refresh action, and unobtrusive theme access.
@MainActor
final class UsagePanelHeaderView: NSView {
    static let viewHeight: CGFloat = 34

    private let wellView = BKIconWellView()
    private let titleLabel: NSTextField = {
        let field = NSTextField(labelWithString: "CCMB")
        field.font = .systemFont(ofSize: 13, weight: .semibold)
        return field
    }()
    private let updatedLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 10)
        field.textColor = CCMBColors.secondary
        field.alignment = .right
        field.lineBreakMode = .byClipping
        return field
    }()
    private let taskStatusPill = TaskStatusPillView(frame: .zero)
    private let refreshButton: RolloverButton = {
        let button = RolloverButton(title: "", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "새로고침")
        button.imagePosition = .imageOnly
        button.toolTip = "새로고침"
        button.setAccessibilityLabel("모든 제공자 사용량 새로 고침")
        return button
    }()
    private let themeButton: ThemeControlButton = {
        let button = ThemeControlButton(title: "테마", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11)
        return button
    }()
    private let settingsButton: RolloverButton = {
        let button = RolloverButton(title: "•••", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 12, weight: .bold)
        button.setAccessibilityLabel("설정 및 추가 기능 펼치기/접기")
        return button
    }()

    var onRefresh: (() -> Void)?
    var onSelectTheme: ((UsagePanelTheme) -> Void)?
    var onToggleSettings: (() -> Void)?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: UsagePanelLayout.viewWidth, height: Self.viewHeight))
        wellView.glyph = .gauge
        addSubview(wellView)
        addSubview(titleLabel)
        addSubview(updatedLabel)
        addSubview(taskStatusPill)
        addSubview(refreshButton)
        addSubview(themeButton)
        addSubview(settingsButton)
        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)
        settingsButton.target = self
        settingsButton.action = #selector(settingsTapped)
        themeButton.onSelect = { [weak self] theme in
            self?.onSelectTheme?(theme)
            self?.applyThemeState()
        }
        applyThemeState()
        layoutContent()
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The verbose "last updated" text is not capacity information: it stays
    /// available as the title's tooltip instead of taking header space.
    func setLastUpdatedText(_ text: String) {
        updatedLabel.stringValue = ""
        titleLabel.toolTip = text.isEmpty ? nil : text
    }

    func setTaskStatus(_ display: NASTaskStatusDisplay) {
        taskStatusPill.apply(display)
        layoutContent()
    }

    override func layout() {
        super.layout()
        layoutContent()
    }

    func setSettingsExpanded(_ expanded: Bool) {
        settingsButton.title = expanded ? "•••" : "•••"
    }

    /// Re-reads the stored theme into the well/labels/theme control, e.g.
    /// after the theme was changed from a different panel instance.
    func applyThemeState() {
        let theme = UsagePanelThemeStore.current
        wellView.theme = theme
        titleLabel.textColor = BKStyleTokens.charcoalInk
        updatedLabel.textColor = BKStyleTokens.secondaryInk
        themeButton.updateDisplay()
        taskStatusPill.apply(taskStatusPill.display)
        layoutContent()
        needsDisplay = true
    }

    /// Header rule in the theme accent (dark themes only).
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        CCMBTheme.fillMenuBackground(of: self)
        guard BKStyleTokens.isAccentTheme else { return }
        BKStyleTokens.structureHairline.setFill()
        let inset = UsagePanelLayout.sidePadding
        NSBezierPath(rect: NSRect(x: inset, y: bounds.maxY - 1, width: max(0, bounds.width - inset * 2), height: 1)).fill()
    }

    @objc private func refreshTapped() {
        onRefresh?()
    }

    @objc private func settingsTapped() {
        onToggleSettings?()
    }

    private func layoutContent() {
        let sidePadding = UsagePanelLayout.sidePadding
        let settingsWidth: CGFloat = 32
        let themeWidth: CGFloat = 84
        let refreshWidth: CGFloat = 28
        let titleWidth: CGFloat = 48
        let buttonHeight: CGFloat = 22
        let buttonY = (Self.viewHeight - buttonHeight) / 2
        wellView.frame = NSRect(x: sidePadding, y: (Self.viewHeight - 18) / 2, width: 18, height: 18)
        titleLabel.frame = NSRect(x: sidePadding + 22, y: (Self.viewHeight - 16) / 2, width: titleWidth, height: 16)
        let settingsX = bounds.width - sidePadding - settingsWidth
        settingsButton.frame = NSRect(x: settingsX, y: buttonY, width: settingsWidth, height: buttonHeight)
        let themeX = settingsX - 4 - themeWidth
        themeButton.frame = NSRect(x: themeX, y: buttonY, width: themeWidth, height: buttonHeight)
        let refreshX = themeX - 4 - refreshWidth
        refreshButton.frame = NSRect(x: refreshX, y: buttonY, width: refreshWidth, height: buttonHeight)
        let pillX = sidePadding + 22 + titleWidth + 4
        let pillHeight: CGFloat = 18
        let pillWidth = min(taskStatusPill.preferredWidth, max(0, refreshX - 6 - pillX))
        taskStatusPill.frame = NSRect(x: pillX, y: (Self.viewHeight - pillHeight) / 2, width: pillWidth, height: pillHeight)
        // The "updated" caption is intentionally empty (see setLastUpdatedText);
        // it takes no width so it can never overlap the pill or the buttons.
        updatedLabel.frame = NSRect(x: pillX + pillWidth, y: (Self.viewHeight - 14) / 2, width: 0, height: 14)
    }
}

/// A persistent companion for the transient status-menu content. Native
/// `NSMenu` tracking always ends when the user clicks elsewhere, so keeping
/// the same live usage summary visible requires a small floating panel rather
/// than trying to override macOS menu dismissal behavior.
@MainActor
final class PinnedUsageWindowController: NSWindowController, NSWindowDelegate {
    // The persistent panel mirrors the status menu's own dashboard stack —
    // usage panel, refresh countdown controls, history chart, usage-page
    // buttons, then the same lower settings rows — edge to edge horizontally,
    // with a small balanced top/bottom margin since this stack is no longer
    // sitting inside an `NSMenu`'s own inset.
    private static let horizontalPadding: CGFloat = 0
    private static let topPadding: CGFloat = 8
    private static let bottomPadding: CGFloat = 8
    private static let sectionGap: CGFloat = 0
    // The panel is narrow (440pt) and shown at its natural size so text keeps
    // the sizes it is designed in; the window can still be resized freely.
    private static let defaultContentScale: CGFloat = 1.00
    private static let minimumContentScale: CGFloat = 0.70
    private static let maximumContentScale: CGFloat = 1.60
    // Separate key from the earlier wide layout, whose stored scale (default
    // 0.80) would make this narrow layout small again.
    private static let contentScaleDefaultsKey = "pinnedUsagePanelContentScaleV2"

    private let headerView = UsagePanelHeaderView()
    private let compactDashboardView = CompactDashboardView()
    private let usagePageButtonsView = UsagePageButtonsView()
    private let refreshIntervalControlsView = RefreshIntervalControlsView()
    private let shareActionsView = SingleActionRowView(title: "사용량 공유")
    private let updateVersionView = VersionOpacityRowView(
        alwaysTitle: "✓ 항상 보기",
        updateTitle: "업데이트 확인…",
        versionTitle: ""
    )
    private let lifecycleActionsView = LifecycleActionsRowView()
    private let containerView = PanelBackgroundView(blendingMode: .behindWindow)
    /// Holds every content view, layered on top of `containerView`, so fading
    /// the background never fades what's drawn on top of it.
    private let contentContainer = NSView()
    /// Everything below the fixed header. It scrolls only when the transient
    /// dropdown is taller than the screen space below its anchor.
    private let bodyScrollView = NSScrollView()
    private let bodyView = NSView()
    /// Top-left point requested by the status item (transient dropdown only).
    private var anchorPoint: NSPoint?
    /// Anchor relative to the status button, to follow it across display changes.
    private var anchorOffset: NSPoint?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    private var hasPositionedWindow = false
    private var isSettingsExpanded = false
    private var lastModel: UsagePanelModel?
    private var lastCodexHistory: UsageHistoryStrip?
    private var lastClaudeHistory: UsageHistoryStrip?
    private var lastGeminiHistory: UsageHistoryStrip?
    private var lastGrokHistory: UsageHistoryStrip?
    private var lastCodexRefreshInterval: Int = 0
    private var lastClaudeRefreshInterval: Int = 0
    private var lastGeminiRefreshInterval: Int = 0
    private var lastGrokRefreshInterval: Int = 0
    /// Children use the panel's fixed natural coordinate system. Resizing the
    /// container's frame while preserving these bounds scales the complete UI
    /// (drawing, hit testing and tracking areas) instead of growing empty space.
    private var naturalContentSize = NSSize(
        width: UsagePanelLayout.viewWidth,
        height: 300
    )
    private var contentScale: CGFloat
    private var isApplyingWindowSize = false
    /// When true, this controller is the status-item's own transient
    /// dropdown replacement rather than the persistent "항상 보기" panel: it
    /// dismisses itself on an outside click or Escape, the same way an
    /// `NSMenu` ends its tracking session, instead of staying open until the
    /// user explicitly closes it.
    private let isTransient: Bool
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?
    private var keyMonitor: Any?
    nonisolated(unsafe) private var maxRelayObserver: NSObjectProtocol?
    private var isObservingMaxRelay = false
    /// The status-item button that opens this transient dropdown, so a click
    /// back on that same button toggles the dropdown closed through
    /// `AppDelegate`'s own action instead of the dismiss monitor closing it
    /// first and `AppDelegate` immediately reopening it.
    var dismissalExcludedView: NSView?

    var onClose: (() -> Void)?
    var onCodexRefreshIntervalChange: ((Int) -> Void)?
    var onClaudeRefreshIntervalChange: ((Int) -> Void)?
    var onGeminiRefreshIntervalChange: ((Int) -> Void)?
    var onGrokRefreshIntervalChange: ((Int) -> Void)?
    var onGrokUsageAction: (() -> Void)?
    var onClaudeUsageAction: (() -> Void)?
    /// Same lower-control actions as the status menu, performed through
    /// callbacks into `AppDelegate` rather than duplicating any business
    /// logic here. "항상 보기" needs no callback of its own when this panel
    /// itself *is* the persistent panel — closing this window already unpins
    /// it via `onClose`. The transient dropdown instead uses
    /// `onToggleAlwaysView` to hand off to that persistent panel.
    var onOpacityChange: ((Double) -> Void)?
    /// Global refresh from the panel header.
    var onRefreshAll: (() -> Void)?
    /// Theme switch from the panel header's unobtrusive selector.
    var onThemeChange: ((UsagePanelTheme) -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onOpenDiagnosticLog: (() -> Void)?
    var onOpenGitHub: (() -> Void)?
    var onToggleLaunchAtLogin: (() -> Void)?
    var onRestart: (() -> Void)?
    var onQuit: (() -> Void)?
    /// Only invoked when `isTransient` is true, from the "항상 보기" row.
    var onToggleAlwaysView: (() -> Void)?
    var isVisible: Bool { window?.isVisible == true }

    static func normalizedContentScale(_ proposedScale: CGFloat) -> CGFloat {
        min(max(proposedScale, minimumContentScale), maximumContentScale)
    }

    init(transient: Bool = false) {
        self.isTransient = transient
        if transient {
            contentScale = 1
        } else if let storedScale = CCMBPreferences.shared.defaults.object(
            forKey: Self.contentScaleDefaultsKey
        ) as? Double {
            contentScale = Self.normalizedContentScale(CGFloat(storedScale))
        } else {
            contentScale = Self.defaultContentScale
        }
        let width = UsagePanelLayout.viewWidth + Self.horizontalPadding * 2
        let styleMask: NSWindow.StyleMask = transient
            ? [.borderless, .nonactivatingPanel]
            : [.borderless, .nonactivatingPanel, .resizable]
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 300),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // The dropdown stays at its status-item anchor, which its height and
        // column choice are computed from; only the pinned panel is draggable.
        panel.isMovableByWindowBackground = !transient
        panel.becomesKeyOnlyIfNeeded = true

        let rootView = NSView(frame: panel.contentRect(forFrameRect: panel.frame))
        rootView.wantsLayer = true
        rootView.layer?.cornerRadius = 10
        rootView.layer?.masksToBounds = true
        containerView.frame = rootView.bounds
        containerView.autoresizingMask = [.width, .height]
        contentContainer.frame = rootView.bounds
        contentContainer.autoresizingMask = [.width, .height]
        rootView.addSubview(containerView)
        rootView.addSubview(contentContainer)
        containerView.rimView.frame = rootView.bounds
        rootView.addSubview(containerView.rimView)
        panel.contentView = rootView

        super.init(window: panel)
        panel.delegate = self
        contentContainer.addSubview(headerView)
        headerView.onRefresh = { [weak self] in
            MaxRelayStore.shared.refreshIfNeeded(force: true)
            self?.onRefreshAll?()
        }
        headerView.onSelectTheme = { [weak self] theme in self?.onThemeChange?(theme) }
        headerView.onToggleSettings = { [weak self] in self?.toggleSettings() }
        maxRelayObserver = NotificationCenter.default.addObserver(
            forName: MaxRelayStore.didUpdateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMaxRelayUpdate()
            }
        }
        bodyScrollView.drawsBackground = false
        bodyScrollView.borderType = .noBorder
        bodyScrollView.scrollerStyle = .overlay
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.hasHorizontalScroller = false
        bodyScrollView.horizontalScrollElasticity = .none
        bodyScrollView.documentView = bodyView
        contentContainer.addSubview(bodyScrollView)
        bodyView.addSubview(compactDashboardView)
        bodyView.addSubview(refreshIntervalControlsView)
        bodyView.addSubview(usagePageButtonsView)
        bodyView.addSubview(shareActionsView)
        bodyView.addSubview(updateVersionView)
        bodyView.addSubview(lifecycleActionsView)
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenChange()
            }
        }

        usagePageButtonsView.codexButton.target = self
        usagePageButtonsView.codexButton.action = #selector(openCodexUsagePage)
        usagePageButtonsView.claudeButton.target = self
        usagePageButtonsView.claudeButton.action = #selector(openClaudeUsagePage)
        usagePageButtonsView.geminiButton.target = self
        usagePageButtonsView.geminiButton.action = #selector(openGeminiUsagePage)
        usagePageButtonsView.grokButton.target = self
        usagePageButtonsView.grokButton.action = #selector(openGrokUsagePage)

        refreshIntervalControlsView.onCodexChange = { [weak self] in self?.onCodexRefreshIntervalChange?($0) }
        refreshIntervalControlsView.onClaudeChange = { [weak self] in self?.onClaudeRefreshIntervalChange?($0) }
        refreshIntervalControlsView.onGeminiChange = { [weak self] in self?.onGeminiRefreshIntervalChange?($0) }
        refreshIntervalControlsView.onGrokChange = { [weak self] in self?.onGrokRefreshIntervalChange?($0) }

        updateVersionView.updateButton.target = self
        updateVersionView.updateButton.action = #selector(triggerCheckForUpdates)
        updateVersionView.opacitySlider.target = self
        updateVersionView.opacitySlider.action = #selector(changeOpacity(_:))

        // The persistent pinned panel only exists while it is visible, so
        // "항상 보기" is always shown checked there; closing this window is
        // itself the unpin action. The transient dropdown instead hands off
        // to that persistent panel and closes itself.
        updateVersionView.alwaysViewButton.target = self
        updateVersionView.alwaysViewButton.action = isTransient
            ? #selector(toggleAlwaysViewTapped)
            : #selector(closeWindow)
        lifecycleActionsView.launchButton.target = self
        lifecycleActionsView.launchButton.action = #selector(triggerToggleLaunchAtLogin)
        lifecycleActionsView.diagnosticButton.target = self
        lifecycleActionsView.diagnosticButton.action = #selector(triggerOpenDiagnosticLog)
        lifecycleActionsView.githubButton.target = self
        lifecycleActionsView.githubButton.action = #selector(triggerOpenGitHub)
        lifecycleActionsView.restartButton.target = self
        lifecycleActionsView.restartButton.action = #selector(triggerRestart)
        lifecycleActionsView.quitButton.target = self
        lifecycleActionsView.quitButton.action = #selector(triggerQuit)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let maxRelayObserver {
            NotificationCenter.default.removeObserver(maxRelayObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    private func handleMaxRelayUpdate() {
        let relayState = MaxRelayStore.shared.state
        DiagnosticLog.shared.log("max_relay_card_apply", ["state": .string(relayState.diagnosticName)])
        compactDashboardView.applyMaxRelay(relayState)
        relayoutWindowForCurrentContent()
    }

    private func statusButtonRect() -> NSRect? {
        guard let view = dismissalExcludedView, let window = view.window else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    /// The screen holding the clicked menu item, or the pinned window itself.
    private func layoutScreen() -> NSScreen? {
        guard let anchor = anchorPoint else { return window?.screen ?? NSScreen.main }
        return dismissalExcludedView?.window?.screen
            ?? NSScreen.screens.first { $0.frame.contains(NSPoint(x: anchor.x, y: anchor.y - 1)) }
            ?? window?.screen
            ?? NSScreen.main
    }

    /// Waits out a window drag, so resizing never fights the pointer.
    private func relayoutAfterScreenMove() {
        if NSEvent.pressedMouseButtons != 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                self?.relayoutAfterScreenMove()
            }
            return
        }
        relayoutWindowForCurrentContent()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        guard !isTransient, !isApplyingWindowSize, hasPositionedWindow else { return }
        relayoutAfterScreenMove()
    }

    private func handleScreenChange() {
        guard anchorPoint != nil || !isTransient else { return }
        if let button = statusButtonRect(), let offset = anchorOffset {
            anchorPoint = NSPoint(x: button.minX + offset.x, y: button.minY + offset.y)
        }
        relayoutWindowForCurrentContent()
    }

    private func relayoutWindowForCurrentContent() {
        let showsSettings = isSettingsExpanded
        let buttonsHeight = showsSettings ? usagePageButtonsView.frame.height : 0
        let shareHeight = showsSettings ? shareActionsView.frame.height : 0
        let controlsHeight = showsSettings ? refreshIntervalControlsView.frame.height : 0
        let versionHeight = showsSettings ? updateVersionView.frame.height : 0
        let lifecycleHeight = showsSettings ? lifecycleActionsView.frame.height : 0
        let settingsGaps = showsSettings ? (Self.sectionGap * 5) : 0

        let headerHeight = UsagePanelHeaderView.viewHeight
        // The dashboard already carries its own bottom padding, so only the
        // expanded settings stack needs the outer one.
        let bottomInset = showsSettings ? Self.bottomPadding : 0
        let chromeHeight = Self.topPadding + headerHeight

        // The threshold is measured on the one-column height only, never on
        // the current layout, so the choice cannot feed back into itself.
        let screen = layoutScreen()
        let visible = screen?.visibleFrame
        var columns = 1
        if let screen, let visible {
            let settingsHeight = buttonsHeight + shareHeight + controlsHeight
                + versionHeight + lifecycleHeight + settingsGaps
            let oneColumnHeight = chromeHeight + bottomInset + settingsHeight
                + compactDashboardView.naturalHeight(columns: 1)
            let isTall = oneColumnHeight >= screen.frame.height * 2 / 3
            let fitsWidth = CompactDashboardView.width(columns: 2) + Self.horizontalPadding * 2 <= visible.width
            columns = isTall && fitsWidth ? 2 : 1
        }
        let contentWidth = CompactDashboardView.width(columns: columns) + Self.horizontalPadding * 2
        // The stored pinned scale is kept; it is only limited to what fits here.
        var scale: CGFloat = 1
        var maximumScale: CGFloat = 1
        var availableHeight = CGFloat.greatestFiniteMagnitude
        if let anchor = anchorPoint, let visible {
            availableHeight = max(chromeHeight + 1, floor(min(anchor.y, visible.maxY) - visible.minY))
        } else if !isTransient {
            maximumScale = Self.maximumContentScale
            if let visible { maximumScale = min(maximumScale, visible.width / contentWidth) }
            scale = min(contentScale, maximumScale)
            if let visible { availableHeight = max(chromeHeight + 1, floor(visible.height / scale)) }
        }

        // Read before anything moves: how far the user has scrolled from the top.
        let clip = bodyScrollView.contentView
        let scrolledFromTop = max(0, bodyView.frame.height - clip.bounds.maxY)

        compactDashboardView.columnCount = columns
        let dashboardHeight = compactDashboardView.frame.height
        // Two columns: refresh, pages and share on the left; version/opacity
        // and lifecycle on the right. Both stacks are three rows tall.
        let stackHeight = columns == 2
            ? max(controlsHeight + buttonsHeight + shareHeight, versionHeight + lifecycleHeight)
            : controlsHeight + buttonsHeight + shareHeight + versionHeight + lifecycleHeight + settingsGaps
        let bodyHeight = bottomInset + stackHeight + dashboardHeight
        let contentHeight = min(chromeHeight + bodyHeight, availableHeight)
        let viewportHeight = contentHeight - chromeHeight
        let overflows = bodyHeight > viewportHeight

        var y = bottomInset
        if showsSettings && columns == 2 {
            let leftX = Self.horizontalPadding + CompactDashboardView.sidePadding
            let cardWidth = CompactDashboardView.viewWidth - CompactDashboardView.sidePadding * 2
            let rightX = leftX + cardWidth + CompactDashboardView.cardGap
            // Bounds crop each row's own side padding, so its content edges
            // land on the card edges above.
            func place(_ row: NSView, x: CGFloat, y: CGFloat) {
                let height = row.frame.height
                row.frame = NSRect(x: x, y: y, width: cardWidth, height: height)
                row.bounds = NSRect(
                    x: UsagePanelLayout.sidePadding, y: 0,
                    width: UsagePanelLayout.contentWidth, height: height
                )
            }
            place(shareActionsView, x: leftX, y: y)
            place(usagePageButtonsView, x: leftX, y: y + shareHeight)
            place(refreshIntervalControlsView, x: leftX, y: y + shareHeight + buttonsHeight)
            place(lifecycleActionsView, x: rightX, y: y)
            place(updateVersionView, x: rightX, y: y + lifecycleHeight)
            y += stackHeight
        } else if showsSettings {
            let rows: [NSView] = [
                lifecycleActionsView, updateVersionView, shareActionsView,
                usagePageButtonsView, refreshIntervalControlsView
            ]
            for row in rows {
                let height = row.frame.height
                row.frame = NSRect(x: Self.horizontalPadding, y: y, width: UsagePanelLayout.viewWidth, height: height)
                row.bounds = NSRect(x: 0, y: 0, width: UsagePanelLayout.viewWidth, height: height)
                y += height + Self.sectionGap
            }
        }
        compactDashboardView.frame.origin = NSPoint(x: Self.horizontalPadding, y: y)

        bodyView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: bodyHeight)
        bodyScrollView.frame = NSRect(x: 0, y: 0, width: contentWidth, height: viewportHeight)
        // Overlay scrollers take no width from the cards.
        bodyScrollView.scrollerStyle = .overlay
        bodyScrollView.hasVerticalScroller = overflows
        bodyScrollView.verticalScrollElasticity = overflows ? .allowed : .none
        let scrollY = max(0, bodyHeight - viewportHeight - scrolledFromTop)
        clip.scroll(to: NSPoint(x: 0, y: scrollY))
        bodyScrollView.reflectScrolledClipView(clip)

        headerView.frame = NSRect(
            x: Self.horizontalPadding,
            y: viewportHeight,
            width: CompactDashboardView.width(columns: columns),
            height: headerHeight
        )
        headerView.needsLayout = true

        if let window {
            let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
            let previousSize = window.frame.size
            naturalContentSize = NSSize(width: contentWidth, height: contentHeight)
            if !isTransient, let visible {
                maximumScale = max(scale, min(maximumScale, visible.height / contentHeight))
            }
            window.aspectRatio = naturalContentSize
            window.contentMinSize = scaledContentSize(scale: isTransient ? 1 : min(Self.minimumContentScale, scale))
            window.contentMaxSize = scaledContentSize(scale: maximumScale)
            isApplyingWindowSize = true
            window.setContentSize(scaledContentSize(scale: scale))
            isApplyingWindowSize = false
            updateScaledContentLayout()
            if let anchor = anchorPoint, let visible {
                window.setFrameTopLeftPoint(NSPoint(
                    x: max(visible.minX, min(anchor.x, visible.maxX - contentWidth)),
                    y: min(anchor.y, visible.maxY)
                ))
            } else if hasPositionedWindow {
                var point = topLeft
                // Only a resize pulls the window back inside the screen.
                if window.frame.size != previousSize, let visible {
                    let size = window.frame.size
                    point.x = max(visible.minX, min(point.x, visible.maxX - size.width))
                    point.y = min(visible.maxY, max(point.y, visible.minY + size.height))
                }
                window.setFrameTopLeftPoint(point)
            }
        }
    }

    private func toggleSettings() {
        isSettingsExpanded.toggle()
        headerView.setSettingsExpanded(isSettingsExpanded)
        if let model = lastModel {
            apply(
                model: model,
                codexHistory: lastCodexHistory,
                claudeHistory: lastClaudeHistory,
                geminiHistory: lastGeminiHistory,
                grokHistory: lastGrokHistory,
                codexRefreshInterval: lastCodexRefreshInterval,
                claudeRefreshInterval: lastClaudeRefreshInterval,
                geminiRefreshInterval: lastGeminiRefreshInterval,
                grokRefreshInterval: lastGrokRefreshInterval
            )
        }
        // Hint that the newly added rows are reachable by scrolling.
        if isSettingsExpanded, bodyScrollView.hasVerticalScroller {
            bodyScrollView.flashScrollers()
        }
    }

    func apply(
        model: UsagePanelModel,
        codexHistory: UsageHistoryStrip?,
        claudeHistory: UsageHistoryStrip?,
        geminiHistory: UsageHistoryStrip?,
        grokHistory: UsageHistoryStrip?,
        codexRefreshInterval: Int,
        claudeRefreshInterval: Int,
        geminiRefreshInterval: Int,
        grokRefreshInterval: Int
    ) {
        lastModel = model
        lastCodexHistory = codexHistory
        lastClaudeHistory = claudeHistory
        lastGeminiHistory = geminiHistory
        lastGrokHistory = grokHistory
        lastCodexRefreshInterval = codexRefreshInterval
        lastClaudeRefreshInterval = claudeRefreshInterval
        lastGeminiRefreshInterval = geminiRefreshInterval
        lastGrokRefreshInterval = grokRefreshInterval

        let theme = UsagePanelThemeStore.current
        window?.appearance = theme.isDark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        containerView.applyTheme(theme)
        compactDashboardView.apply(
            model: model,
            codexHistory: codexHistory,
            claudeHistory: claudeHistory,
            geminiHistory: geminiHistory
        )
        if isVisible {
            MaxRelayStore.shared.refreshIfNeeded(force: false)
        }
        refreshIntervalControlsView.apply(
            codex: codexRefreshInterval,
            claude: claudeRefreshInterval,
            gemini: geminiRefreshInterval,
            grok: grokRefreshInterval
        )

        let showsSettings = isSettingsExpanded
        refreshIntervalControlsView.isHidden = !showsSettings
        usagePageButtonsView.isHidden = !showsSettings
        shareActionsView.isHidden = !showsSettings
        updateVersionView.isHidden = !showsSettings
        lifecycleActionsView.isHidden = !showsSettings

        headerView.applyThemeState()
        headerView.setSettingsExpanded(showsSettings)
        relayoutWindowForCurrentContent()
    }

    /// Syncs the parts of the lower controls that are not covered by `apply`
    /// (dashboard content) but still need to mirror `AppDelegate`'s own
    /// state: the version string and the "자동 실행" checkmark.
    func applyLowerControlsState(
        versionText: String,
        launchAtLoginEnabled: Bool,
        alwaysViewEnabled: Bool,
        claudeLoginRequired: Bool = false,
        claudeLoginInProgress: Bool = false,
        grokLoginRequired: Bool = false,
        grokLoginInProgress: Bool = false
    ) {
        updateVersionView.setVersionText(versionText)
        updateVersionView.alwaysViewButton.title = (isTransient ? alwaysViewEnabled : true)
            ? "✓ 항상 보기"
            : "항상 보기"
        lifecycleActionsView.launchButton.title = launchAtLoginEnabled ? "✓ 자동 실행" : "자동 실행"
        usagePageButtonsView.applyClaudeAuthState(
            loginRequired: claudeLoginRequired,
            loginInProgress: claudeLoginInProgress
        )
        usagePageButtonsView.applyGrokAuthState(
            loginRequired: grokLoginRequired,
            loginInProgress: grokLoginInProgress
        )
    }

    /// Header state that changes independently of the dashboard model:
    /// the last-refresh caption and the stored theme selection.
    func applyHeaderState(lastUpdatedText: String, taskStatus: NASTaskStatusDisplay = .hidden) {
        headerView.setLastUpdatedText(lastUpdatedText)
        headerView.setTaskStatus(taskStatus)
        headerView.applyThemeState()
        headerView.setSettingsExpanded(isSettingsExpanded)
    }

    /// 열려 있는 패널(설정 줄 포함)을 현재 팔레트로 바로 다시 칠한다. 사용량 자료가 아직 없어도 적용한다.
    func refreshTheme() {
        let theme = UsagePanelThemeStore.current
        window?.appearance = theme.isDark ? NSAppearance(named: .darkAqua) : NSAppearance(named: .aqua)
        containerView.applyTheme(theme)
        if let contentView = window?.contentView { CCMBTheme.refresh(contentView) }
    }

    func show() {
        HTTThemeCenter.shared.requestAccountRefresh()
        refreshTheme()
        if !isObservingMaxRelay {
            isObservingMaxRelay = true
            MaxRelayStore.shared.beginObserving()
        }
        // Show the store's current state at once, then re-read the config.
        handleMaxRelayUpdate()
        MaxRelayStore.shared.refreshIfNeeded(force: true)
        if !hasPositionedWindow {
            // Size first (pinned), so centering uses the final layout.
            if !isTransient, lastModel != nil { relayoutWindowForCurrentContent() }
            window?.center()
            hasPositionedWindow = true
        }
        showWindow(nil)
        window?.orderFrontRegardless()
        if isTransient {
            installDismissMonitors()
        }
    }

    /// Sets this window's top-left corner directly, the same anchor point
    /// `NSMenu.popUp` used to take, and marks the window as already
    /// positioned so a later `apply(...)` height change keeps this corner
    /// fixed instead of re-centering. Used by the transient status-item
    /// dropdown, which must reopen at the status button every time rather
    /// than remembering a dragged position the way the pinned panel does.
    func positionTopLeft(_ point: NSPoint) {
        window?.setFrameTopLeftPoint(point)
        hasPositionedWindow = true
        guard isTransient else { return }
        anchorPoint = point
        anchorOffset = statusButtonRect().map { NSPoint(x: point.x - $0.minX, y: point.y - $0.minY) }
        // A fresh opening starts at the top of the content.
        bodyScrollView.contentView.scroll(to: NSPoint(
            x: 0,
            y: max(0, bodyView.frame.height - bodyScrollView.contentView.bounds.height)
        ))
        relayoutWindowForCurrentContent()
    }

    func updateRefreshCountdown(codex: Int?, claude: Int?, gemini: Int?, grok: Int?) {
        refreshIntervalControlsView.updateCountdown(codex: codex, claude: claude, gemini: gemini, grok: grok)
    }

    func setShareMenu(_ menu: NSMenu) {
        shareActionsView.setMenu(menu)
    }

    /// Fades only `containerView`'s material background, so every row reads
    /// at the same background opacity the user picked while every label,
    /// chart, and button stays fully opaque. Also keeps this window's own
    /// slider in sync when the opacity was changed from the other panel
    /// instead (status dropdown vs. pinned "항상 보기").
    func setOpacity(_ opacity: Double) {
        containerView.setOpacity(opacity)
        updateVersionView.setOpacity(opacity)
    }

    func windowWillClose(_ notification: Notification) {
        removeDismissMonitors()
        if isObservingMaxRelay {
            isObservingMaxRelay = false
            MaxRelayStore.shared.endObserving()
        }
        onClose?()
    }

    func windowDidResize(_ notification: Notification) {
        guard !isTransient, !isApplyingWindowSize,
              let contentView = window?.contentView,
              naturalContentSize.width > 0 else { return }
        contentScale = Self.normalizedContentScale(
            contentView.bounds.width / naturalContentSize.width
        )
        updateScaledContentLayout()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !isTransient else { return }
        CCMBPreferences.shared.defaults.set(Double(contentScale), forKey: Self.contentScaleDefaultsKey)
        // The visible natural height depends on the scale.
        relayoutWindowForCurrentContent()
    }

    private func scaledContentSize(scale: CGFloat) -> NSSize {
        NSSize(
            width: naturalContentSize.width * scale,
            height: naturalContentSize.height * scale
        )
    }

    private func updateScaledContentLayout() {
        guard let rootView = window?.contentView else { return }
        containerView.frame = rootView.bounds
        containerView.rimView.frame = rootView.bounds
        contentContainer.frame = rootView.bounds
        contentContainer.bounds = NSRect(origin: .zero, size: naturalContentSize)
    }

    /// Ends the transient dropdown's tracking session the same way an
    /// `NSMenu` does: any mouse click outside its own window, or Escape,
    /// closes it. Installed only while visible and torn down on close, so a
    /// stray monitor never outlives this window.
    private func installDismissMonitors() {
        guard outsideClickMonitor == nil else { return }
        // AppKit always invokes event monitor handlers on the main thread,
        // but their closure types aren't `@MainActor`-annotated, so accessing
        // this `@MainActor` controller's own state inside them needs
        // `assumeIsolated` rather than an `async` hop — the hop would make it
        // impossible to synchronously decide the handler's `NSEvent?` result.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Status-bar clicks may arrive through the global monitor.
                // Let the button's mouse-up action close this same panel;
                // closing on mouse-down here would make that action reopen it.
                if let excludedView = self.dismissalExcludedView,
                   let excludedWindow = excludedView.window {
                    let buttonRect = excludedWindow.convertToScreen(
                        excludedView.convert(excludedView.bounds, to: nil)
                    )
                    if buttonRect.contains(NSEvent.mouseLocation) { return }
                }
                self.close()
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, event.window !== window else { return }
                if let excludedView = self.dismissalExcludedView, let excludedWindow = excludedView.window,
                   event.window === excludedWindow {
                    let locationInView = excludedView.convert(event.locationInWindow, from: nil)
                    if excludedView.bounds.contains(locationInView) { return }
                }
                self.close()
            }
            return event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 /* Escape */ else { return event }
            MainActor.assumeIsolated { self?.close() }
            return nil
        }
    }

    private func removeDismissMonitors() {
        [outsideClickMonitor, localClickMonitor, keyMonitor].forEach { monitor in
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
        outsideClickMonitor = nil
        localClickMonitor = nil
        keyMonitor = nil
    }

    @objc private func openCodexUsagePage() {
        NSWorkspace.shared.open(UsageDashboardURLs.codex)
    }

    @objc private func openClaudeUsagePage() {
        if let onClaudeUsageAction {
            onClaudeUsageAction()
        } else {
            NSWorkspace.shared.open(UsageDashboardURLs.claude)
        }
    }

    @objc private func openGeminiUsagePage() {
        ProviderUsageWindow.show(url: UsageDashboardURLs.gemini, title: "Gemini · 제공사 화면에서 확인")
    }

    @objc private func openGrokUsagePage() {
        if let onGrokUsageAction {
            onGrokUsageAction()
        } else {
            ProviderUsageWindow.show(url: UsageDashboardURLs.grok, title: "Grok · 제공사 화면에서 확인")
        }
    }

    @objc private func closeWindow() {
        close()
    }

    /// Only wired up when `isTransient`: hands off to the persistent "항상
    /// 보기" panel and closes this dropdown, mirroring how selecting any
    /// item in the old `NSMenu`-based dropdown ended its tracking session.
    @objc private func toggleAlwaysViewTapped() {
        onToggleAlwaysView?()
        close()
    }

    @objc private func triggerCheckForUpdates() {
        onCheckForUpdates?()
    }

    @objc private func triggerOpenDiagnosticLog() {
        onOpenDiagnosticLog?()
    }

    @objc private func triggerOpenGitHub() {
        onOpenGitHub?()
    }

    @objc private func triggerToggleLaunchAtLogin() {
        onToggleLaunchAtLogin?()
    }

    @objc private func triggerRestart() {
        onRestart?()
    }

    @objc private func triggerQuit() {
        onQuit?()
    }

    @objc private func changeOpacity(_ sender: NSSlider) {
        onOpacityChange?(sender.doubleValue)
    }
}

/// One full-width lower action row used where the status menu presents a
/// native submenu item. The pinned panel uses the same label and opens that
/// very same submenu through an AppDelegate callback.
@MainActor
final class SingleActionRowView: NSView, CCMBThemeRefreshing {
    private static let viewHeight: CGFloat = UsagePanelLayout.controlRowHeight
    private let title: String
    let button: NSPopUpButton

    override var isFlipped: Bool { true }

    init(title: String) {
        self.title = title
        button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.addItem(withTitle: title)
        super.init(frame: NSRect(x: 0, y: 0, width: UsagePanelLayout.viewWidth, height: Self.viewHeight))
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 12, weight: .regular)
        button.alignment = .left
        button.setAccessibilityLabel("사용량 공유")
        addSubview(button)
        let inset = UsagePanelLayout.controlVerticalInset
        button.frame = NSRect(
            x: UsagePanelLayout.columnX[0],
            y: inset,
            width: UsagePanelLayout.viewWidth - UsagePanelLayout.columnX[0] * 2,
            height: Self.viewHeight - inset * 2
        )
    }

    func refreshTheme() {
        let palette = BKStyleTokens.currentPalette
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 6
        button.layer?.borderWidth = 1
        button.layer?.backgroundColor = palette.surface.cgColor
        button.layer?.borderColor = palette.border2.cgColor
        button.menu?.appearance = CCMBTheme.appearance
        button.menu?.items.first?.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: button.font ?? NSFont.systemFont(ofSize: 12),
            .foregroundColor: palette.text
        ])
        button.contentTintColor = palette.text
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        CCMBTheme.fillMenuBackground(of: self)
    }

    func setMenu(_ menu: NSMenu) {
        // In pull-down mode AppKit uses the first item as the control's
        // persistent title and handles menu tracking itself. This avoids
        // trying to start a second manual tracking loop from an NSButton
        // action inside a nonactivating panel.
        let titleItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        titleItem.isEnabled = false
        menu.insertItem(titleItem, at: 0)
        button.menu = menu
        button.selectItem(at: 0)
        refreshTheme()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

enum UsageDashboardURLs {
    static let codex = URL(string: "https://chatgpt.com/settings/usage?tab=overview")!
    static let claude = URL(string: "https://claude.ai/settings/usage")!
    static let gemini = URL(string: "https://gemini.google.com/usage")!
    static let grok = URL(string: "https://grok.com/?_s=billing")!
}

/// Compact three-button row linking to each provider's usage page
/// web pages, replacing separate vertical menu rows with one native view
/// hosted as a single `NSMenuItem`, directly above the refresh item. Shares
/// the split usage panel's own column geometry.
@MainActor
final class UsagePageButtonsView: NSView, CCMBThemeRefreshing {
    private static let viewWidth: CGFloat = UsagePanelLayout.viewWidth
    private static let viewHeight: CGFloat = UsagePanelLayout.controlRowHeight

    let codexButton: RolloverButton
    let claudeButton: RolloverButton
    let geminiButton: RolloverButton
    let grokButton: RolloverButton
    private let dividers: [NSView] = (0..<UsagePanelLayout.columnCount - 1).map { _ in
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = CCMBColors.line.cgColor
        return view
    }

    override var isFlipped: Bool { true }

    init() {
        codexButton = Self.makeButton(title: "Codex 사용량 페이지", accessibilityLabel: "Codex 사용량 페이지 열기")
        claudeButton = Self.makeButton(title: "Claude 사용량 페이지", accessibilityLabel: "Claude 사용량 페이지 열기")
        geminiButton = Self.makeButton(title: "Gemini 사용량 페이지", accessibilityLabel: "Gemini 사용량 페이지 열기")
        grokButton = Self.makeButton(title: "Grok 사용량 페이지", accessibilityLabel: "Grok 사용량 페이지 열기")
        super.init(frame: NSRect(x: 0, y: 0, width: Self.viewWidth, height: Self.viewHeight))

        addSubview(codexButton)
        addSubview(claudeButton)
        addSubview(geminiButton)
        // The Grok button stays configured (auth states included) but out of
        // the visible row while its column is hidden.
        // Quiet/neutral at rest; each button only takes on its provider's
        // brand color while the pointer is over it.
        codexButton.hoverTintColor = UsageBrandColors.codex
        claudeButton.hoverTintColor = UsageBrandColors.claude
        geminiButton.hoverTintColor = UsageBrandColors.geminiText
        grokButton.hoverTintColor = GrokBrandColor.mark
        dividers.forEach(addSubview)
        setAccessibilityElement(false)
        layoutButtons()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refreshTheme() {
        dividers.forEach { $0.layer?.backgroundColor = CCMBColors.line.cgColor }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        CCMBTheme.fillMenuBackground(of: self)
    }

    func applyGrokAuthState(loginRequired: Bool, loginInProgress: Bool) {
        if loginInProgress {
            grokButton.title = "Grok 인증 중…"
            grokButton.setAccessibilityLabel("Grok 인증 진행 중")
            grokButton.isEnabled = false
        } else if loginRequired {
            grokButton.title = "Grok 로그인"
            grokButton.setAccessibilityLabel("브라우저에서 Grok 로그인")
            grokButton.isEnabled = true
        } else {
            grokButton.title = "Grok 사용량 페이지"
            grokButton.setAccessibilityLabel("Grok 사용량 페이지 열기")
            grokButton.isEnabled = true
        }
    }

    func applyClaudeAuthState(loginRequired: Bool, loginInProgress: Bool) {
        if loginInProgress {
            claudeButton.title = "Claude 연결 중…"
            claudeButton.setAccessibilityLabel("Claude 계정 연결 진행 중")
            claudeButton.isEnabled = false
        } else if loginRequired {
            claudeButton.title = "Claude 계정 연결"
            claudeButton.setAccessibilityLabel("브라우저에서 Claude 계정 연결")
            claudeButton.isEnabled = true
        } else {
            claudeButton.title = "Claude 사용량 페이지"
            claudeButton.setAccessibilityLabel("Claude 사용량 페이지 열기")
            claudeButton.isEnabled = true
        }
    }

    private static func makeButton(title: String, accessibilityLabel: String) -> RolloverButton {
        let button = RolloverButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 11, weight: .regular)
        button.setAccessibilityLabel(accessibilityLabel)
        button.setAccessibilityRole(.button)
        return button
    }

    private func layoutButtons() {
        let inset = UsagePanelLayout.controlVerticalInset
        let buttonHeight = Self.viewHeight - inset * 2
        let y = inset
        let buttons = [codexButton, claudeButton, geminiButton]

        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: UsagePanelLayout.columnX[index], y: y, width: UsagePanelLayout.columnWidth(for: index), height: buttonHeight)
        }
        for (index, divider) in dividers.enumerated() {
            divider.frame = NSRect(x: UsagePanelLayout.dividerX(after: index), y: 5, width: 1, height: Self.viewHeight - 10)
        }
    }
}

/// Compact control button that shows a provider's live refresh countdown
/// while closed and, on click, an explicit `NSMenu` listing every supported
/// interval with the configured one checkmarked.
///
/// `NSPopUpButton` hosted inside a custom `NSMenuItem` view does not reliably
/// open once the surrounding status-item `NSMenu` starts tracking, so this
/// button builds and pops up its own top-level menu instead. When hosted
/// inside a menu, the enclosing menu's tracking is cancelled first and the
/// interval menu is shown on the next run-loop turn, using a screen-space
/// origin captured before that menu's window goes away — the same mechanism
/// therefore also works unchanged for the pinned panel's ordinary window.
@MainActor
private final class IntervalControlButton: RolloverButton {
    var options: [Int] = []
    var selectedSeconds: Int = 0
    var providerLabel: String = ""
    var onSelect: ((Int) -> Void)?

    /// Updates the closed-state title/tooltip/accessibility value with the
    /// live countdown, or an explicit "off" state when disabled.
    func updateDisplay(remainingSeconds: Int?) {
        let status = remainingSeconds.map { "\(Self.durationTitle($0)) 후" } ?? "끔"
        title = "\(providerLabel) · \(status)"
        toolTip = "\(status) · 클릭해 갱신 시간 목록 열기"
        setAccessibilityValue(status)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let frameInWindow = convert(bounds, to: nil)
        let screenOrigin = window.convertToScreen(frameInWindow).origin
        let hostMenu = enclosingMenuItem?.menu
        hostMenu?.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            self?.presentIntervalMenu(at: screenOrigin)
        }
    }

    private func presentIntervalMenu(at screenOrigin: NSPoint) {
        let menu = NSMenu()
        menu.appearance = CCMBTheme.appearance
        for seconds in options {
            let item = NSMenuItem(
                title: seconds == UsageCore.smartRefreshPreference
                    ? "스마트 (30초→2→5분)"
                    : (seconds == 0 ? "끔" : Self.durationTitle(seconds)),
                action: #selector(selectInterval(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = seconds
            item.state = seconds == selectedSeconds ? .on : .off
            menu.addItem(item)
        }
        _ = menu.popUp(positioning: nil, at: screenOrigin, in: nil)
    }

    @objc private func selectInterval(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? Int else { return }
        selectedSeconds = seconds
        onSelect?(seconds)
    }

    static func durationTitle(_ seconds: Int) -> String {
        if seconds >= 3_600 {
            let hours = seconds / 3_600
            let minutes = (seconds % 3_600) / 60
            return minutes == 0 ? "\(hours)시간" : "\(hours)시간 \(minutes)분"
        }
        if seconds >= 60 {
            let minutes = seconds / 60
            let remainder = seconds % 60
            return remainder == 0 ? "\(minutes)분" : "\(minutes)분 \(remainder)초"
        }
        return "\(max(0, seconds))초"
    }
}

/// Three aligned refresh-cadence controls shared by the status menu and the
/// persistent panel. Each exposes every supported value in an explicit list
/// instead of making the user cycle through them one click at a time, and
/// shows a live per-second countdown while closed.
@MainActor
final class RefreshIntervalControlsView: NSView {
    private static let viewHeight: CGFloat = UsagePanelLayout.controlRowHeight

    private let codexButton = IntervalControlButton()
    private let claudeButton = IntervalControlButton()
    private let geminiButton = IntervalControlButton()
    private let grokButton = IntervalControlButton()

    var onCodexChange: ((Int) -> Void)?
    var onClaudeChange: ((Int) -> Void)?
    var onGeminiChange: ((Int) -> Void)?
    var onGrokChange: ((Int) -> Void)?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: UsagePanelLayout.viewWidth, height: Self.viewHeight))
        let controls = [codexButton, claudeButton, geminiButton, grokButton]
        let optionSets = [
            UsageCore.refreshIntervalOptions,
            UsageCore.claudeRefreshIntervalOptions,
            UsageCore.geminiRefreshIntervalOptions,
            UsageCore.grokRefreshIntervalOptions
        ]
        let labels = ["Codex", "Claude", "Gemini", "Grok"]
        let accessibilityLabels = ["Codex 갱신 시간", "Claude 갱신 시간", "Gemini 갱신 시간", "Grok 갱신 시간"]
        let callbacks: [(Int) -> Void] = [
            { [weak self] in self?.onCodexChange?($0) },
            { [weak self] in self?.onClaudeChange?($0) },
            { [weak self] in self?.onGeminiChange?($0) },
            { [weak self] in self?.onGrokChange?($0) }
        ]
        for index in controls.indices {
            configure(
                controls[index],
                options: optionSets[index],
                providerLabel: labels[index],
                accessibilityLabel: accessibilityLabels[index],
                onSelect: callbacks[index]
            )
        }
        // The Grok control stays configured but out of the visible row while
        // its column is hidden.
        [codexButton, claudeButton, geminiButton].forEach { addSubview($0) }
        codexButton.restingTitleColor = UsageBrandColors.codex
        claudeButton.restingTitleColor = UsageBrandColors.claude
        geminiButton.restingTitleColor = UsageBrandColors.geminiText
        layoutControls()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        CCMBTheme.fillMenuBackground(of: self)
    }

    func apply(codex: Int, claude: Int, gemini: Int, grok: Int) {
        codexButton.selectedSeconds = codex
        claudeButton.selectedSeconds = claude
        geminiButton.selectedSeconds = gemini
        grokButton.selectedSeconds = grok
    }

    /// Drives the live per-second countdown shown on each closed button.
    func updateCountdown(codex: Int?, claude: Int?, gemini: Int?, grok: Int?) {
        codexButton.updateDisplay(remainingSeconds: codex)
        claudeButton.updateDisplay(remainingSeconds: claude)
        geminiButton.updateDisplay(remainingSeconds: gemini)
        grokButton.updateDisplay(remainingSeconds: grok)
    }

    private func configure(
        _ control: IntervalControlButton,
        options: [Int],
        providerLabel: String,
        accessibilityLabel: String,
        onSelect: @escaping (Int) -> Void
    ) {
        control.options = options
        control.providerLabel = providerLabel
        control.onSelect = onSelect
        control.bezelStyle = .rounded
        control.controlSize = .small
        control.font = .systemFont(ofSize: 11, weight: .regular)
        control.alignment = .center
        control.setAccessibilityLabel(accessibilityLabel)
        control.updateDisplay(remainingSeconds: nil)
    }

    private func layoutControls() {
        let controls = [codexButton, claudeButton, geminiButton]
        let inset = UsagePanelLayout.controlVerticalInset
        for (index, button) in controls.enumerated() {
            button.frame = NSRect(
                x: UsagePanelLayout.columnX[index],
                y: inset,
                width: UsagePanelLayout.columnWidth(for: index),
                height: Self.viewHeight - inset * 2
            )
        }
    }
}

/// A compact action row used by the menu's lower controls. Keeping these
/// actions in shared geometry makes each group scan as one unit.
@MainActor
final class MenuActionRowView: NSView, CCMBThemeRefreshing {
    private static let viewHeight: CGFloat = UsagePanelLayout.controlRowHeight
    let buttons: [NSButton]
    private let dividers: [NSView]

    var leftButton: NSButton { buttons[0] }
    var rightButton: NSButton { buttons[1] }

    override var isFlipped: Bool { true }

    init(titles: [String]) {
        precondition(titles.count >= 2)
        buttons = titles.map(Self.makeButton(title:))
        dividers = (0..<(titles.count - 1)).map { _ in
            let view = NSView()
            view.wantsLayer = true
            view.layer?.backgroundColor = CCMBColors.line.cgColor
            return view
        }
        super.init(frame: NSRect(x: 0, y: 0, width: UsagePanelLayout.viewWidth, height: Self.viewHeight))
        buttons.forEach(addSubview)
        dividers.forEach(addSubview)
        layoutButtons()
    }

    func refreshTheme() {
        dividers.forEach { $0.layer?.backgroundColor = CCMBColors.line.cgColor }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        CCMBTheme.fillMenuBackground(of: self)
    }

    convenience init(leftTitle: String, rightTitle: String) {
        self.init(titles: [leftTitle, rightTitle])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeButton(title: String) -> NSButton {
        let button = RolloverButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 12, weight: .regular)
        button.alignment = .center
        return button
    }

    private func layoutButtons() {
        let gap: CGFloat = 6
        let sidePadding = UsagePanelLayout.sidePadding
        let verticalInset = UsagePanelLayout.controlVerticalInset

        if buttons.count <= UsagePanelLayout.columnCount {
            for (index, button) in buttons.enumerated() {
                button.frame = NSRect(
                    x: UsagePanelLayout.columnX[index],
                    y: verticalInset,
                    width: UsagePanelLayout.columnWidth(for: index),
                    height: Self.viewHeight - verticalInset * 2
                )
            }
            for (index, divider) in dividers.enumerated() {
                divider.frame = NSRect(
                    x: UsagePanelLayout.dividerX(after: index),
                    y: 5,
                    width: 1,
                    height: Self.viewHeight - 10
                )
            }
            return
        }

        let availableWidth = bounds.width - sidePadding * 2
        let width = (availableWidth - (gap * CGFloat(buttons.count - 1))) / CGFloat(buttons.count)
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(
                x: sidePadding + CGFloat(index) * (width + gap),
                y: verticalInset,
                width: width,
                height: Self.viewHeight - verticalInset * 2
            )
        }
        for (index, divider) in dividers.enumerated() {
            divider.frame = NSRect(
                x: sidePadding + width + gap / 2 + CGFloat(index) * (width + gap),
                y: 5,
                width: 1,
                height: Self.viewHeight - 10
            )
        }
    }
}

/// Three-column lifecycle row. The second and third provider-width cells are
/// each split evenly between their closely related actions — support
/// destinations, then restart/quit — keeping the outer grid aligned with
/// every row above it.
@MainActor
final class LifecycleActionsRowView: NSView, CCMBThemeRefreshing {
    private static let viewHeight: CGFloat = UsagePanelLayout.controlRowHeight
    private static let innerGap: CGFloat = 2

    let launchButton = LifecycleActionsRowView.makeButton(title: "자동 실행")
    let diagnosticButton = LifecycleActionsRowView.makeButton(title: "진단")
    let githubButton = LifecycleActionsRowView.makeButton(title: "GitHub")
    let restartButton = LifecycleActionsRowView.makeButton(title: "다시 시작")
    let quitButton = LifecycleActionsRowView.makeButton(title: "종료")
    private let columnDividers: [NSView] = (0..<UsagePanelLayout.columnCount - 1).map { _ in
        LifecycleActionsRowView.makeDivider()
    }
    private let supportDivider = LifecycleActionsRowView.makeDivider()
    private let lifecycleDivider = LifecycleActionsRowView.makeDivider()

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: NSRect(
            x: 0,
            y: 0,
            width: UsagePanelLayout.viewWidth,
            height: Self.viewHeight
        ))
        [launchButton, diagnosticButton, githubButton, restartButton, quitButton].forEach(addSubview)
        columnDividers.forEach(addSubview)
        addSubview(supportDivider)
        addSubview(lifecycleDivider)
        layoutButtons()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeButton(title: String) -> NSButton {
        let button = RolloverButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 12, weight: .regular)
        button.alignment = .center
        return button
    }

    func refreshTheme() {
        (columnDividers + [supportDivider, lifecycleDivider]).forEach { $0.layer?.backgroundColor = CCMBColors.line.cgColor }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        CCMBTheme.fillMenuBackground(of: self)
    }

    private static func makeDivider() -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = CCMBColors.line.cgColor
        return view
    }

    private func layoutButtons() {
        let inset = UsagePanelLayout.controlVerticalInset
        let buttonHeight = Self.viewHeight - inset * 2
        let col0Width = UsagePanelLayout.columnWidth(for: 0)
        let col1Width = UsagePanelLayout.columnWidth(for: 1)
        let col2Width = UsagePanelLayout.columnWidth(for: 2)
        launchButton.frame = NSRect(x: UsagePanelLayout.columnX[0], y: inset, width: col0Width, height: buttonHeight)

        let supportX = UsagePanelLayout.columnX[1]
        let halfWidth1 = (col1Width - Self.innerGap) / 2
        diagnosticButton.frame = NSRect(x: supportX, y: inset, width: halfWidth1, height: buttonHeight)
        githubButton.frame = NSRect(
            x: supportX + halfWidth1 + Self.innerGap,
            y: inset,
            width: halfWidth1,
            height: buttonHeight
        )
        let lifecycleX = UsagePanelLayout.columnX[2]
        let halfWidth2 = (col2Width - Self.innerGap) / 2
        restartButton.frame = NSRect(x: lifecycleX, y: inset, width: halfWidth2, height: buttonHeight)
        quitButton.frame = NSRect(
            x: lifecycleX + halfWidth2 + Self.innerGap,
            y: inset,
            width: halfWidth2,
            height: buttonHeight
        )

        for (index, divider) in columnDividers.enumerated() {
            divider.frame = NSRect(
                x: UsagePanelLayout.dividerX(after: index),
                y: 5,
                width: 1,
                height: Self.viewHeight - 10
            )
        }
        supportDivider.frame = NSRect(
            x: supportX + col1Width / 2,
            y: 7,
            width: 1,
            height: Self.viewHeight - 14
        )
        lifecycleDivider.frame = NSRect(
            x: lifecycleX + col2Width / 2,
            y: 7,
            width: 1,
            height: Self.viewHeight - 14
        )
    }
}

/// Three-column settings row: always-on-top, combined update/version, opacity.
@MainActor
final class VersionOpacityRowView: NSView, CCMBThemeRefreshing {
    private static let viewHeight: CGFloat = UsagePanelLayout.controlRowHeight * 2
    private static let cellInset: CGFloat = UsagePanelLayout.controlVerticalInset

    let alwaysViewButton: NSButton
    /// One clickable control carrying both the update action and the current
    /// version text, via `setVersionText(_:)`.
    let updateButton: NSButton
    let opacitySlider: NSSlider
    private let updateTitle: String
    private let opacityLabel = NSTextField(labelWithString: "투명도")
    private let opacityValueLabel = NSTextField(labelWithString: "100%")
    private let dividers: [NSView]

    override var isFlipped: Bool { true }

    init(alwaysTitle: String, updateTitle: String, versionTitle: String) {
        self.updateTitle = updateTitle
        alwaysViewButton = Self.makeButton(title: alwaysTitle)
        updateButton = Self.makeButton(title: updateTitle)
        opacitySlider = NSSlider(
            value: 1,
            minValue: UsageCore.minimumPanelOpacity,
            maxValue: 1,
            target: nil,
            action: nil
        )
        dividers = (0..<UsagePanelLayout.columnCount - 1).map { _ in
            let view = NSView()
            view.wantsLayer = true
            view.layer?.backgroundColor = CCMBColors.line.cgColor
            return view
        }
        super.init(frame: NSRect(x: 0, y: 0, width: UsagePanelLayout.viewWidth, height: Self.viewHeight))
        addSubview(alwaysViewButton)
        addSubview(updateButton)
        addSubview(opacityLabel)
        addSubview(opacitySlider)
        addSubview(opacityValueLabel)
        dividers.forEach(addSubview)

        opacitySlider.controlSize = .small
        opacitySlider.isContinuous = true
        opacitySlider.setAccessibilityLabel("패널 투명도")
        opacityLabel.font = .systemFont(ofSize: 11, weight: .regular)
        opacityLabel.textColor = CCMBColors.secondary
        opacityLabel.alignment = .left
        opacityValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        opacityValueLabel.textColor = CCMBColors.secondary
        opacityValueLabel.alignment = .right
        setVersionText(versionTitle)
        setOpacity(1)
        layoutSubviews()
        refreshTheme()
    }

    func refreshTheme() {
        opacityLabel.textColor = CCMBColors.secondary
        opacityValueLabel.textColor = CCMBColors.secondary
        opacitySlider.trackFillColor = CCMBColors.accent
        dividers.forEach { $0.layer?.backgroundColor = CCMBColors.line.cgColor }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        CCMBTheme.fillMenuBackground(of: self)
    }

    /// Shows the current version on the same clickable update control.
    func setVersionText(_ text: String) {
        let compactVersion = text
            .replacingOccurrences(of: "현재 버전 ", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let compactUpdateTitle = updateTitle.replacingOccurrences(of: "…", with: "")
        updateButton.title = compactVersion.isEmpty
            ? updateTitle
            : "\(compactUpdateTitle) · \(compactVersion)"
        updateButton.setAccessibilityLabel(
            text.isEmpty ? updateTitle : "\(updateTitle), \(text)"
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static func makeButton(title: String) -> NSButton {
        let button = RolloverButton(title: title, target: nil, action: nil)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 12, weight: .regular)
        button.alignment = .center
        return button
    }

    func setOpacity(_ opacity: Double) {
        let normalizedOpacity = UsageCore.normalizedPanelOpacity(opacity)
        opacitySlider.doubleValue = normalizedOpacity
        let percent = Int((normalizedOpacity * 100).rounded())
        opacityValueLabel.stringValue = "\(percent)%"
        opacitySlider.setAccessibilityValueDescription("\(percent)%")
    }

    private func layoutSubviews() {
        // Two rows in the narrow panel: the two buttons share the first, the
        // opacity slider gets the whole second row.
        let verticalInset = Self.cellInset
        let rowHeight = UsagePanelLayout.controlRowHeight
        let sidePadding = UsagePanelLayout.sidePadding
        let gap: CGFloat = 8
        let buttonWidth = (bounds.width - sidePadding * 2 - gap) / 2
        alwaysViewButton.frame = NSRect(
            x: sidePadding,
            y: verticalInset,
            width: buttonWidth,
            height: rowHeight - verticalInset * 2
        )
        updateButton.frame = NSRect(
            x: sidePadding + buttonWidth + gap,
            y: verticalInset,
            width: buttonWidth,
            height: rowHeight - verticalInset * 2
        )
        let textY = rowHeight + (rowHeight - 16) / 2
        let sliderY = rowHeight + (rowHeight - 20) / 2
        let valueWidth: CGFloat = 40
        let labelWidth: CGFloat = 44
        let contentX = sidePadding + 4
        let valueX = bounds.width - sidePadding - 4 - valueWidth
        let sliderX = contentX + labelWidth + 6
        opacityLabel.frame = NSRect(x: contentX, y: textY, width: labelWidth, height: 16)
        opacitySlider.frame = NSRect(x: sliderX, y: sliderY, width: valueX - 6 - sliderX, height: 20)
        opacityValueLabel.frame = NSRect(x: valueX, y: textY, width: valueWidth, height: 16)

        dividers.forEach { $0.isHidden = true }
    }
}

private let iso8601Formatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
}()

/// Outcome of a `ClaudeOAuthUsageClient.fetchIfDue` attempt. The
/// `skipped*` cases are routine scheduling decisions, not failures — every
/// other case is an explicit, sanitized (no tokens/bodies/secrets) reason
/// the caller can log and surface so stale data is never presented as
/// healthy current data.
enum ClaudeUsageFetchOutcome {
    case success(ClaudeUsageSnapshot)
    case skippedInFlight
    /// The persisted request cadence has not elapsed yet. Carries the exact
    /// next eligible instant so an app relaunch cannot postpone the retry by
    /// another full refresh interval.
    case skippedThrottled(retryAt: Date)
    /// A prior 429's backoff window is still active, so this call never hit
    /// the network. Carries the same `retryAt` the original `.rateLimited`
    /// outcome stored, so the UI's countdown stays accurate.
    case skippedRateLimitBackoff(retryAt: Date)
    case noCredential
    case credentialUnavailable
    /// An actual 429 response, with the backoff deadline computed from its
    /// `Retry-After` header (or the conservative fallback).
    case rateLimited(retryAt: Date)
    /// The provider explicitly rejected CCMB's credential after recovery.
    case authenticationRecoveryFailed
    case httpFailure(status: Int)
    case transportFailure
    case decodeFailure

    /// Sanitized, single-line reason safe for the app's private log. `nil`
    /// for routine skips (including an active rate-limit backoff) so they
    /// don't spam the log on every timer tick.
    var diagnosticDescription: String? {
        switch self {
        case .success, .skippedInFlight, .skippedThrottled, .skippedRateLimitBackoff:
            return nil
        case .noCredential:
            return "no Claude credential found"
        case .credentialUnavailable:
            return "Claude credential temporarily unavailable"
        case .rateLimited(let retryAt):
            return "http 429, backoff until epoch \(Int(retryAt.timeIntervalSince1970))"
        case .authenticationRecoveryFailed:
            return "Claude authentication failed"
        case .httpFailure(let status):
            return "http \(status)"
        case .transportFailure:
            return "network error"
        case .decodeFailure:
            return "response decode failed"
        }
    }

    /// Short Korean label safe to show next to the stale Claude panel data.
    var staleReasonLabel: String? {
        switch self {
        case .success, .skippedInFlight, .skippedThrottled, .skippedRateLimitBackoff:
            return nil
        case .noCredential:
            return "인증 정보 없음"
        case .credentialUnavailable:
            return "저장된 인증 정보 접근 실패 · 다시 시도"
        case .rateLimited:
            return "요청 제한(429)"
        case .authenticationRecoveryFailed:
            return "아래 버튼으로 Claude 다시 연결"
        case .httpFailure(let status):
            return "서버 오류(\(status))"
        case .transportFailure:
            return "네트워크 오류"
        case .decodeFailure:
            return "응답 처리 실패"
        }
    }

    /// Present only for `.rateLimited`/`.skippedRateLimitBackoff`, so the
    /// caller can render a live countdown from a stored `retryAt` without
    /// needing a fresh fetch on every UI refresh.
    var rateLimitRetryAt: Date? {
        switch self {
        case .rateLimited(let retryAt), .skippedRateLimitBackoff(let retryAt):
            return retryAt
        default:
            return nil
        }
    }
}

/// Fetches Claude account rate-limit usage directly from Anthropic's
/// undocumented OAuth usage endpoint, using CCMB's own browser-authorized
/// OAuth account and automatically refreshed access token. This endpoint is not
/// officially documented for third-party use and may change or stop
/// working without notice — the caller receives a `ClaudeUsageFetchOutcome`
/// so it can fall back to the passive statusLine cache (`ClaudeUsageStore`)
/// while making the failure visible instead of presenting stale data as
/// healthy.
enum ClaudeOAuthUsageClient {
    private static let lastFetchDefaultsKey = "claudeUsageLastFetchAt"
    private static let rateLimitRetryDefaultsKey = "claudeUsageRateLimitRetryAt"
    private static let consecutiveRateLimitsDefaultsKey = "claudeUsageConsecutiveRateLimits"
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!

    /// Tokens a profile fetch has already been attempted for, so the
    /// unofficial endpoint is hit at most once per process per token
    /// regardless of how many usage fetches succeed afterward.
    @MainActor private static var attemptedProfileTokens = Set<String>()
    @MainActor private static var latestAccountInfo: ClaudeAccountInfo?
    // Mutated both when a fetch is kicked off (main actor caller) and when the
    // background URLSession completion handler finishes; isolate to the main
    // actor and hop back onto it in the completion handler instead of touching
    // these from the URLSession callback's background queue directly.
    @MainActor private static var lastFetchDate: Date? =
        CCMBPreferences.shared.defaults.object(forKey: lastFetchDefaultsKey) as? Date
    @MainActor private static var isFetchInFlight = false
    /// Set from a 429's `Retry-After`; cleared on the next success. While in
    /// the future, `fetchIfDue` skips the network call entirely instead of
    /// retrying into another rate limit.
    @MainActor private static var rateLimitRetryAt: Date? =
        CCMBPreferences.shared.defaults.object(forKey: rateLimitRetryDefaultsKey) as? Date
    /// Persist the breaker step alongside its deadline so relaunching CCMB
    /// cannot collapse a multi-hour circuit back to the first one-hour step.
    @MainActor private static var consecutiveRateLimits =
        min(max(CCMBPreferences.shared.defaults.integer(forKey: consecutiveRateLimitsDefaultsKey), 0), 4)

    /// - Parameter minimumInterval: Floor on how often this endpoint is
    ///   actually hit, independent of how often the caller asks. The caller
    ///   applies CCMB's 90-second Claude safety floor before invoking this.
    @MainActor
    static func fetchIfDue(minimumInterval: TimeInterval, completion: @escaping (ClaudeUsageFetchOutcome) -> Void) {
        guard !isFetchInFlight else {
            completion(.skippedInFlight)
            return
        }
        let now = Date()
        if let rateLimitRetryAt, ClaudeUsageCore.shouldSkipRateLimitBackoff(retryAt: rateLimitRetryAt, now: now) {
            completion(.skippedRateLimitBackoff(retryAt: rateLimitRetryAt))
            return
        }
        if ClaudeUsageCore.shouldThrottleFetch(minimumInterval: minimumInterval, lastFetchDate: lastFetchDate, now: now),
           let lastFetchDate {
            completion(.skippedThrottled(retryAt: lastFetchDate.addingTimeInterval(minimumInterval)))
            return
        }

        isFetchInFlight = true
        ClaudeOAuthAccountClient.accessToken { result in
            switch result {
            case .success(let token):
                performFetch(token: token, completion: completion)
            case .failure(let error):
                isFetchInFlight = false
                completion(tokenFailureOutcome(error))
            }
        }
    }

    private static func tokenFailureOutcome(_ error: Error) -> ClaudeUsageFetchOutcome {
        guard let error = error as? ClaudeOAuthAccountError else { return .transportFailure }
        switch error {
        case .noCredential: return .noCredential
        case .keychain: return .credentialUnavailable
        case .credentialRejected: return .authenticationRecoveryFailed
        case .http(let status): return .httpFailure(status: status)
        case .transport: return .transportFailure
        case .invalidResponse, .callbackUnavailable, .stateMismatch, .cancelled: return .decodeFailure
        }
    }

    @MainActor
    static func resetAfterAccountConnection() {
        lastFetchDate = nil
        rateLimitRetryAt = nil
        consecutiveRateLimits = 0
        CCMBPreferences.shared.defaults.removeObject(forKey: lastFetchDefaultsKey)
        CCMBPreferences.shared.defaults.removeObject(forKey: rateLimitRetryDefaultsKey)
        CCMBPreferences.shared.defaults.removeObject(forKey: consecutiveRateLimitsDefaultsKey)
    }

    @MainActor
    private static func performFetch(
        token: String,
        allowAuthenticationRecovery: Bool = true,
        completion: @escaping (ClaudeUsageFetchOutcome) -> Void
    ) {
        isFetchInFlight = true
        let fetchDate = Date()
        let nextRateLimitCount = min(consecutiveRateLimits + 1, 4)
        lastFetchDate = fetchDate
        CCMBPreferences.shared.defaults.set(fetchDate, forKey: lastFetchDefaultsKey)

        var request = URLRequest(url: usageURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "development"
        request.setValue("CCMB/\(appVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        URLSession.shared.dataTask(with: request) { data, response, _ in
            let now = Date()
            let outcome: ClaudeUsageFetchOutcome
            DiagnosticLog.shared.log("claude_usage_response", [
                "status": .int((response as? HTTPURLResponse)?.statusCode ?? 0),
                "elapsedSeconds": .double(now.timeIntervalSince(fetchDate))
            ])
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 200 {
                    if let data, let snapshot = parse(data) {
                        outcome = .success(snapshot)
                    } else {
                        outcome = .decodeFailure
                    }
                } else if http.statusCode == 429 {
                    let backoffSeconds = ClaudeUsageCore.rateLimitBackoffSeconds(
                        retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"),
                        consecutiveRateLimits: nextRateLimitCount,
                        now: now
                    )
                    outcome = .rateLimited(retryAt: now.addingTimeInterval(backoffSeconds))
                } else if http.statusCode == 401 {
                    outcome = .authenticationRecoveryFailed
                } else {
                    outcome = .httpFailure(status: http.statusCode)
                }
            } else {
                outcome = .transportFailure
            }
            DispatchQueue.main.async { @MainActor in
                isFetchInFlight = false
                switch outcome {
                case .success(let snapshot):
                    rateLimitRetryAt = nil
                    CCMBPreferences.shared.defaults.removeObject(forKey: rateLimitRetryDefaultsKey)
                    consecutiveRateLimits = 0
                    CCMBPreferences.shared.defaults.removeObject(forKey: consecutiveRateLimitsDefaultsKey)
                    fetchProfileIfNeeded(token: token) { accountInfo in
                        completion(.success(accountInfo.map(snapshot.withAccount) ?? snapshot))
                    }
                case .authenticationRecoveryFailed where allowAuthenticationRecovery:
                    // Discard only the short-lived access token. The CCMB-owned
                    // refresh token remains in Keychain and obtains a new access
                    // token before the one permitted retry.
                    isFetchInFlight = true
                    ClaudeOAuthAccountClient.clearCachedAccessToken()
                    ClaudeOAuthAccountClient.accessToken { result in
                        isFetchInFlight = false
                        switch result {
                        case .success(let refreshedToken):
                            performFetch(
                                token: refreshedToken,
                                allowAuthenticationRecovery: false,
                                completion: completion
                            )
                        case .failure(let error):
                            completion(tokenFailureOutcome(error))
                        }
                    }
                case .rateLimited(let retryAt):
                    rateLimitRetryAt = retryAt
                    CCMBPreferences.shared.defaults.set(retryAt, forKey: rateLimitRetryDefaultsKey)
                    consecutiveRateLimits = nextRateLimitCount
                    CCMBPreferences.shared.defaults.set(nextRateLimitCount, forKey: consecutiveRateLimitsDefaultsKey)
                    completion(outcome)
                default:
                    completion(outcome)
                }
            }
        }.resume()
    }

    /// Fetches Claude account identity (email, organization) from the
    /// undocumented `/api/oauth/profile` endpoint using the same Bearer
    /// token as the usage fetch that just succeeded. At most one attempt is
    /// made per token per process; later usage fetches with the same token
    /// reuse whatever this first attempt returned (including `nil` on
    /// failure) without hitting the network again. A failure here never
    /// surfaces as a usage-refresh failure — it only leaves account info
    /// absent.
    @MainActor
    private static func fetchProfileIfNeeded(token: String, completion: @escaping (ClaudeAccountInfo?) -> Void) {
        guard !attemptedProfileTokens.contains(token) else {
            completion(latestAccountInfo)
            return
        }
        attemptedProfileTokens.insert(token)

        var request = URLRequest(url: profileURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.timeoutInterval = 10

        URLSession.shared.dataTask(with: request) { data, response, _ in
            var accountInfo: ClaudeAccountInfo?
            if let http = response as? HTTPURLResponse, http.statusCode == 200, let data {
                accountInfo = parseProfile(data)
            }
            DispatchQueue.main.async { @MainActor in
                latestAccountInfo = accountInfo
                completion(accountInfo)
            }
        }.resume()
    }

    private struct ProfileResponse: Decodable {
        struct Account: Decodable {
            let email: String?
            let emailAddress: String?
            enum CodingKeys: String, CodingKey {
                case email
                case emailAddress = "email_address"
            }
        }
        struct Organization: Decodable {
            let name: String?
            let uuid: String?
        }
        let account: Account?
        let organization: Organization?
    }

    /// Internal (not `private`) so unit tests can exercise response parsing
    /// via `@testable import` without a live network fetch.
    static func parseProfile(_ data: Data) -> ClaudeAccountInfo? {
        guard let response = try? JSONDecoder().decode(ProfileResponse.self, from: data) else { return nil }
        let email = response.account?.email ?? response.account?.emailAddress
        let organizationName = response.organization?.name
        let organizationUUID = response.organization?.uuid
        guard email != nil || organizationName != nil || organizationUUID != nil else { return nil }
        return ClaudeAccountInfo(email: email, organizationName: organizationName, organizationUUID: organizationUUID)
    }

    private struct UsageWindow: Decodable {
        let utilization: Double?
        let usage: Double?
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case usage
            case resetsAt = "resets_at"
        }

        var value: Double? { utilization ?? usage }
    }

    private struct UsageResponse: Decodable {
        let fiveHour: UsageWindow?
        let sevenDay: UsageWindow?
        let sevenDayOpus: UsageWindow?
        let sevenDaySonnet: UsageWindow?
        let limits: [LimitEntry]?
        let extraUsage: ExtraUsageResponse?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case sevenDayOpus = "seven_day_opus"
            case sevenDaySonnet = "seven_day_sonnet"
            case limits
            case extraUsage = "extra_usage"
        }

        /// `fiveHour`/`sevenDay` keep the pre-existing strict behavior (a
        /// malformed core field still fails the whole response). The newer
        /// optional fields are decoded leniently so a malformed
        /// `seven_day_opus`/`seven_day_sonnet`, `limits[]` entry, or
        /// `extra_usage` degrades to unavailable instead of breaking the
        /// core five-hour/weekly parse.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            fiveHour = try container.decodeIfPresent(UsageWindow.self, forKey: .fiveHour)
            sevenDay = try container.decodeIfPresent(UsageWindow.self, forKey: .sevenDay)
            sevenDayOpus = (try? container.decodeIfPresent(UsageWindow.self, forKey: .sevenDayOpus)) ?? nil
            sevenDaySonnet = (try? container.decodeIfPresent(UsageWindow.self, forKey: .sevenDaySonnet)) ?? nil
            limits = (try? container.decodeIfPresent([LimitEntry].self, forKey: .limits)) ?? nil
            extraUsage = (try? container.decodeIfPresent(ExtraUsageResponse.self, forKey: .extraUsage)) ?? nil
        }
    }

    /// A dynamic entry from `limits[]`. Only entries carrying a nonempty
    /// `scope.model.display_name` and a numeric `percent` become a
    /// model-specific weekly row — this naturally excludes session- and
    /// global-scoped entries in the same array.
    private struct LimitEntry: Decodable {
        struct Scope: Decodable {
            struct Model: Decodable {
                let displayName: String?
                enum CodingKeys: String, CodingKey {
                    case displayName = "display_name"
                }
            }
            let model: Model?
        }

        let percent: Double?
        let resetsAt: String?
        let scope: Scope?

        enum CodingKeys: String, CodingKey {
            case percent
            case resetsAt = "resets_at"
            case scope
        }
    }

    /// Optional pay-as-you-go spend info. Field names vary across API
    /// versions, so every known variant is decoded and reconciled defensively
    /// in `parseExtraUsage`.
    private struct ExtraUsageResponse: Decodable {
        let isEnabled: Bool?
        let monthlyLimit: Double?
        let monthlyCreditLimit: Double?
        let spendLimitAmountCents: Double?
        let usedCredits: Double?
        let balanceCents: Double?
        let currency: String?
        let spendLimitCurrency: String?

        enum CodingKeys: String, CodingKey {
            case isEnabled = "is_enabled"
            case monthlyLimit = "monthly_limit"
            case monthlyCreditLimit = "monthly_credit_limit"
            case spendLimitAmountCents = "spend_limit_amount_cents"
            case usedCredits = "used_credits"
            case balanceCents = "balance_cents"
            case currency
            case spendLimitCurrency = "spend_limit_currency"
        }
    }

    /// The live endpoint returns `resets_at` with fractional seconds
    /// (e.g. `2026-08-17T16:50:00.014898+00:00`), which the plain
    /// `iso8601Formatter` (used elsewhere for the statusLine cache's
    /// whole-second timestamps) can't parse.
    private static let resetsAtFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func parseResetsAt(_ string: String?) -> Date? {
        guard let string else { return nil }
        return resetsAtFormatter.date(from: string) ?? iso8601Formatter.date(from: string)
    }

    /// Legacy `seven_day_opus`/`seven_day_sonnet` rows come first (in that
    /// order), followed by any dynamic model-scoped `limits[]` entries in
    /// their original API order.
    private static func parseModelWeeklyLimits(_ response: UsageResponse) -> [ClaudeModelWeeklyLimit] {
        var limits: [ClaudeModelWeeklyLimit] = []

        if let opus = response.sevenDayOpus, let percent = opus.value {
            limits.append(ClaudeModelWeeklyLimit(modelName: "Opus", usedPercent: percent, resetsAt: parseResetsAt(opus.resetsAt)))
        }
        if let sonnet = response.sevenDaySonnet, let percent = sonnet.value {
            limits.append(ClaudeModelWeeklyLimit(modelName: "Sonnet", usedPercent: percent, resetsAt: parseResetsAt(sonnet.resetsAt)))
        }
        for entry in response.limits ?? [] {
            guard let displayName = entry.scope?.model?.displayName, !displayName.isEmpty,
                  let percent = entry.percent
            else { continue }
            limits.append(ClaudeModelWeeklyLimit(modelName: displayName, usedPercent: percent, resetsAt: parseResetsAt(entry.resetsAt)))
        }

        return limits
    }

    /// Missing, disabled, or malformed `extra_usage` all resolve to `nil`
    /// rather than failing the whole parse.
    private static func parseExtraUsage(_ raw: ExtraUsageResponse?) -> ClaudeExtraUsage? {
        guard let raw, raw.isEnabled == true else { return nil }

        let limitCents = raw.monthlyLimit ?? raw.monthlyCreditLimit ?? raw.spendLimitAmountCents
        let usedCents = raw.usedCredits ?? raw.balanceCents
        guard limitCents != nil || usedCents != nil else { return nil }

        return ClaudeExtraUsage(
            limitCents: limitCents,
            usedCents: usedCents,
            currency: raw.currency ?? raw.spendLimitCurrency
        )
    }

    /// Internal (not `private`) so unit tests can exercise response parsing
    /// via `@testable import` without a live network fetch.
    static func parse(_ data: Data) -> ClaudeUsageSnapshot? {
        guard let response = try? JSONDecoder().decode(UsageResponse.self, from: data) else { return nil }
        let snapshot = ClaudeUsageSnapshot(
            quotaSource: "anthropic-oauth-usage",
            model: nil,
            weeklyUsedPercent: response.sevenDay?.value,
            weeklyResetsAt: parseResetsAt(response.sevenDay?.resetsAt),
            fiveHourUsedPercent: response.fiveHour?.value,
            fiveHourResetsAt: parseResetsAt(response.fiveHour?.resetsAt),
            contextUsedPercent: nil,
            contextRemainingPercent: nil,
            sessionCostUSD: nil,
            publishedAt: Date(),
            modelWeeklyLimits: parseModelWeeklyLimits(response),
            extraUsage: parseExtraUsage(response.extraUsage)
        )
        // A syntactically valid 200 with no core quota is not a successful
        // usage observation. Treat it as a decode failure so it cannot close
        // an open 429 circuit or make an older value look freshly verified.
        return snapshot.hasRateLimitUsage ? snapshot : nil
    }
}

// MARK: - Inline Responsive SwiftUI Renderer

@MainActor
final class InlineUsagePanelState: ObservableObject {
    @Published var model: UsagePanelModel?
    @Published var isNASMode: Bool = false
    @Published var exaone: EXAONEQuotaSnapshot?
    @Published var exaoneSamples: [UsageConsumptionSample] = []
}

public struct HTTCCMBInlineDashboard: View {
    @StateObject private var state = InlineUsagePanelState()
    private let width: CGFloat

    public init(width: CGFloat) {
        self.width = width
    }

    public var body: some View {
        InlineUsagePanelView(state: state, availableWidth: width)
            .onAppear {
                HTTCCMBRuntime.attachInlineState(state)
                MaxRelayStore.shared.beginObserving()
            }
            .onDisappear {
                MaxRelayStore.shared.endObserving()
            }
    }
}

private enum InlineDashboardCard {
    case codex(UsagePanelColumn)
    case claude(UsagePanelColumn)
    case geminiAccount(InlineGeminiAccountData)
    case exaone(EXAONEQuotaSnapshot?, samples: [UsageConsumptionSample])
    case maxRelay(MaxRelayDisplayState)
}

private struct InlineGeminiAccountData {
    let accountTitle: String
    let serviceID: NASServiceID?
    let accentColor: NSColor
    let accountLine: String?
    let refreshLine: String?
    let quotas: [UsagePanelQuota]
    let resetHints: [String]
    let statusLines: [String]
    let statusColor: NSColor
    let extraRows: [UsagePanelRow]
}

struct InlineUsagePanelView: View {
    @ObservedObject var state: InlineUsagePanelState
    @ObservedObject private var maxRelayStore = MaxRelayStore.shared
    let availableWidth: CGFloat

    private func columnCount(for itemCount: Int) -> Int {
        let maxColumns: Int
        if availableWidth >= 1040 {
            maxColumns = 3
        } else if availableWidth >= 680 {
            maxColumns = 2
        } else {
            maxColumns = 1
        }
        return min(maxColumns, max(1, itemCount))
    }

    var body: some View {
        let gap: CGFloat = 12
        Group {
            if let model = state.model {
                let cards = cardItems(from: model)
                let columns = columnCount(for: cards.count)
                let cardWidth = max(240, (availableWidth - gap * CGFloat(max(0, columns - 1))) / CGFloat(columns))
                let rows = chunked(cards, size: columns)
                VStack(alignment: .leading, spacing: gap) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, rowCards in
                        HStack(alignment: .top, spacing: gap) {
                            ForEach(Array(rowCards.enumerated()), id: \.offset) { _, card in
                                cardView(card)
                                    .frame(minWidth: cardWidth, maxWidth: cardWidth, maxHeight: .infinity, alignment: .topLeading)
                            }
                            if rowCards.count < columns {
                                ForEach(0..<(columns - rowCards.count), id: \.self) { _ in
                                    Spacer(minLength: 0)
                                        .frame(width: cardWidth)
                                }
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                Text("아직 확인되지 않음/갱신 중")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.httMuted)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
            }
        }
        .frame(width: availableWidth, alignment: .topLeading)
    }

    private func chunked<T>(_ items: [T], size: Int) -> [[T]] {
        guard size > 0, !items.isEmpty else { return [] }
        return stride(from: 0, to: items.count, by: size).map {
            Array(items[$0..<min($0 + size, items.count)])
        }
    }

    private func cardItems(from model: UsagePanelModel) -> [InlineDashboardCard] {
        let geminiAccounts = splitGeminiAccounts(from: model.gemini)
        var items: [InlineDashboardCard] = [
            .codex(model.codex),
            .claude(model.claude)
        ]
        if let main = geminiAccounts.first {
            items.append(.geminiAccount(main))
        }
        if geminiAccounts.count > 1 {
            items.append(.geminiAccount(geminiAccounts[1]))
        }
        items.append(.exaone(state.exaone, samples: state.exaoneSamples))
        items.append(.maxRelay(maxRelayStore.state))
        if geminiAccounts.count > 2 {
            for extra in geminiAccounts.dropFirst(2) {
                items.append(.geminiAccount(extra))
            }
        }
        return items
    }

    private func splitGeminiAccounts(from column: UsagePanelColumn) -> [InlineGeminiAccountData] {
        func resetValue(_ keys: [String]) -> String {
            column.allRows.first(where: { row in keys.contains(where: { row.label.contains($0) }) })?.value ?? ""
        }

        let mainAccountLine = column.accountLines.first(where: { $0.contains("본") })
            ?? column.accountLines.first
        let secondAccountLine = column.accountLines.first(where: { $0.contains("부") || $0.contains("제2") })
            ?? (column.accountLines.count > 1 ? column.accountLines[1] : nil)

        let mainStatus = column.statusLines.filter { $0.contains("본계정") || (!$0.contains("부계정") && !$0.contains("제2")) }
        let secondStatus = column.statusLines.filter { $0.contains("부계정") || $0.contains("제2") }

        let mainQuotas: [UsagePanelQuota]
        let mainResets: [String]
        let secondQuotas: [UsagePanelQuota]
        let secondResets: [String]

        if !column.quotaGroups.isEmpty {
            let firstGroup = column.quotaGroups[0]
            mainQuotas = firstGroup.quotas
            mainResets = firstGroup.detailLines
            if column.quotaGroups.count > 1 {
                let secondGroup = column.quotaGroups[1]
                secondQuotas = secondGroup.quotas
                secondResets = secondGroup.detailLines
            } else {
                secondQuotas = [column.tertiaryQuota, column.quaternaryQuota].compactMap { $0 }
                secondResets = [resetValue(["부 세션 초기화", "O세션 초기화"]), resetValue(["부 주간 초기화", "O주간 초기화"])]
            }
        } else {
            mainQuotas = [column.quota, column.secondaryQuota].compactMap { $0 }
            mainResets = [resetValue(["본 세션 초기화", "C세션 초기화"]), resetValue(["본 주간 초기화", "C주간 초기화"])]
            secondQuotas = [column.tertiaryQuota, column.quaternaryQuota].compactMap { $0 }
            secondResets = [resetValue(["부 세션 초기화", "O세션 초기화"]), resetValue(["부 주간 초기화", "O주간 초기화"])]
        }

        let resetKeys = ["세션 초기화", "주간 초기화", "잔여율"]
        let extraRows = column.allRows.filter { row in
            !resetKeys.contains(where: { row.label.contains($0) })
        }

        var accounts: [InlineGeminiAccountData] = [
            InlineGeminiAccountData(
                accountTitle: "본계정",
                serviceID: .gemini,
                accentColor: UsageBrandColors.geminiMainAccount,
                accountLine: mainAccountLine,
                refreshLine: column.refreshLine,
                quotas: mainQuotas,
                resetHints: mainResets,
                statusLines: mainStatus,
                statusColor: column.statusColor,
                extraRows: extraRows.filter { !$0.label.contains("부 ") && !$0.label.contains("제2") }
            ),
            InlineGeminiAccountData(
                accountTitle: "제2계정",
                serviceID: .gemini2,
                accentColor: UsageBrandColors.geminiSecondAccount,
                accountLine: secondAccountLine,
                refreshLine: column.refreshLine,
                quotas: secondQuotas,
                resetHints: secondResets,
                statusLines: secondStatus,
                statusColor: column.statusColor,
                extraRows: extraRows.filter { $0.label.contains("부 ") || $0.label.contains("제2") }
            )
        ]

        if !column.supplementalQuotas.isEmpty {
            let thirdLine = column.accountLines.count > 2 ? column.accountLines[2] : nil
            accounts.append(
                InlineGeminiAccountData(
                    accountTitle: "제3계정",
                    serviceID: nil,
                    accentColor: UsageBrandColors.geminiThirdAccount,
                    accountLine: thirdLine,
                    refreshLine: column.refreshLine,
                    quotas: column.supplementalQuotas,
                    resetHints: [resetValue(["3 세션 초기화"]), resetValue(["3 주간 초기화"])],
                    statusLines: [],
                    statusColor: column.statusColor,
                    extraRows: []
                )
            )
        }

        return accounts
    }

    @ViewBuilder
    private func cardView(_ card: InlineDashboardCard) -> some View {
        switch card {
        case .codex(let column):
            InlineServiceCard(column: column, iconKind: .codex, nasServiceID: .codex)
        case .claude(let column):
            InlineServiceCard(column: column, iconKind: .claude, nasServiceID: .claude)
        case .geminiAccount(let account):
            InlineGeminiAccountCard(account: account)
        case .exaone(let snapshot, let samples):
            InlineExaoneCard(snapshot: snapshot, samples: samples)
        case .maxRelay(let relayState):
            InlineMaxRelayCard(state: relayState)
        }
    }
}

private struct InlineServiceSymbolView: NSViewRepresentable {
    let kind: CompactServiceIconView.IconKind

    func makeNSView(context: Context) -> CompactServiceIconView {
        let view = CompactServiceIconView()
        view.kind = kind
        return view
    }

    func updateNSView(_ nsView: CompactServiceIconView, context: Context) {
        nsView.kind = kind
    }
}

private struct InlineCardHeaderView: View {
    let iconKind: CompactServiceIconView.IconKind
    let title: String
    let subtitle: String?
    let subtitleColor: Color?
    let trailingText: String?

    init(
        iconKind: CompactServiceIconView.IconKind,
        title: String,
        subtitle: String? = nil,
        subtitleColor: Color? = nil,
        trailingText: String? = nil
    ) {
        self.iconKind = iconKind
        self.title = title
        self.subtitle = subtitle
        self.subtitleColor = subtitleColor
        self.trailingText = trailingText
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            InlineServiceSymbolView(kind: iconKind)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(subtitleColor ?? Color(nsColor: CCMBDashPalette.muted))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            if let trailingText, !trailingText.isEmpty {
                Text(trailingText)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.httMuted)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct InlineTrendSeriesData {
    let samples: [UsageConsumptionSample]
    let segmentKeys: [Int]?
    let gapSeconds: TimeInterval
    let accentColor: Color
    let emptyMessage: String

    static func loadNAS(serviceID: NASServiceID, accentColor: Color) -> InlineTrendSeriesData {
        let defaultGap: TimeInterval = 900
        guard let historyData = CCMBPreferences.shared.defaults.data(forKey: CCMBPreferences.nasHistoryV2DefaultsKey),
              let history = NASHistoryV2Core.parse(historyData) else {
            return InlineTrendSeriesData(
                samples: [],
                segmentKeys: nil,
                gapSeconds: defaultGap,
                accentColor: accentColor,
                emptyMessage: "기록 없음"
            )
        }
        guard let serviceData = CCMBPreferences.shared.defaults.data(forKey: CCMBPreferences.nasServiceCacheDefaultsKey),
              let nasState = NASFourServiceState.decodeCache(serviceData),
              let entry = nasState.slot(serviceID).lastGood else {
            return InlineTrendSeriesData(
                samples: [],
                segmentKeys: nil,
                gapSeconds: defaultGap,
                accentColor: accentColor,
                emptyMessage: "기록 없음"
            )
        }
        let raw = history.series[serviceID.rawValue]
        if let expected = entry.historyIdentity, raw?.identityGeneration != expected {
            return InlineTrendSeriesData(
                samples: [],
                segmentKeys: nil,
                gapSeconds: defaultGap,
                accentColor: accentColor,
                emptyMessage: "기록 없음"
            )
        }
        if entry.historyIdentity == nil,
           let actualRef = entry.actualAccountRef,
           actualRef != serviceID.accountRef {
            return InlineTrendSeriesData(
                samples: [],
                segmentKeys: nil,
                gapSeconds: defaultGap,
                accentColor: accentColor,
                emptyMessage: "기록 없음"
            )
        }
        let samples = NASHistoryChartCore.samples(raw, unit: .percent)
        let segmentKeys = NASHistoryChartCore.segmentKeys(raw, unit: .percent)
        let gapSeconds = history.window?.gapSeconds ?? defaultGap
        return InlineTrendSeriesData(
            samples: samples,
            segmentKeys: segmentKeys,
            gapSeconds: gapSeconds,
            accentColor: accentColor,
            emptyMessage: "기록 없음"
        )
    }
}

private struct InlineMetricTileView: View {
    let caption: String
    let valueText: String
    let accentColor: Color
    let fraction: Double?
    let resetHint: String?
    let isUnknown: Bool

    init(
        caption: String,
        valueText: String,
        accentColor: Color,
        fraction: Double? = nil,
        resetHint: String? = nil,
        isUnknown: Bool = false
    ) {
        self.caption = caption
        self.valueText = valueText
        self.accentColor = accentColor
        self.fraction = fraction
        self.resetHint = resetHint
        self.isUnknown = isUnknown
    }

    private var formattedResetHint: String? {
        guard let resetHint else { return nil }
        let trimmed = resetHint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(caption)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.httMuted)
                .fixedSize(horizontal: false, vertical: true)

            Text(isUnknown ? "—" : valueText)
                .font(.system(size: 20, weight: .bold).monospacedDigit())
                .foregroundColor(isUnknown ? .secondary : accentColor)
                .fixedSize(horizontal: false, vertical: true)

            if let fraction, !isUnknown {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.09))
                        Capsule()
                            .fill(accentColor)
                            .frame(width: max(0, proxy.size.width * min(max(fraction, 0), 1)))
                    }
                }
                .frame(height: 4)
            }

            if let formattedResetHint {
                Text(formattedResetHint)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.httMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(caption)
        .accessibilityValue(isUnknown ? "미확인" : valueText)
    }
}

private struct InlineServiceCard: View {
    let column: UsagePanelColumn
    let iconKind: CompactServiceIconView.IconKind
    let nasServiceID: NASServiceID

    private var allQuotas: [UsagePanelQuota] {
        var items: [UsagePanelQuota] = []
        if let q = column.quota { items.append(q) }
        if let q = column.secondaryQuota {
            let isDuplicateCodexWeekly = column.title.contains("Codex")
                && column.quota?.displayStyle == .ring
                && q.displayStyle == .ring
                && column.quota?.caption == q.caption
                && q.caption.contains("주간")
            if !isDuplicateCodexWeekly {
                items.append(q)
            }
        }
        if let q = column.tertiaryQuota { items.append(q) }
        if let q = column.quaternaryQuota { items.append(q) }
        items.append(contentsOf: column.supplementalQuotas)
        return items
    }

    private func resetValue(_ keys: [String]) -> String? {
        let value = column.allRows.first(where: { row in keys.contains(where: { row.label.contains($0) }) })?.value
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private func resetHint(for quota: UsagePanelQuota, at index: Int) -> String? {
        if column.title.contains("Claude") {
            switch index {
            case 0: return resetValue(["세션 초기화"])
            case 1: return column.tertiaryQuota != nil ? resetValue(["Fable 초기화"]) : resetValue(["주간 초기화"])
            case 2: return resetValue(["주간 초기화"])
            default: return nil
            }
        }
        if column.title.contains("Codex") && quota.displayStyle == .ring {
            return resetValue(["주간 초기화"])
        }
        return nil
    }

    private func formattedCreditValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let number = Double(trimmed) else { return raw }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSNumber(value: number)) ?? raw
    }

    private var hasErrorStatus: Bool {
        column.statusColor == CCMBColors.danger || column.statusColor == CCMBColors.warn
    }

    private var shownResetLabels: Set<String> {
        var labels = Set<String>()
        let ringQuotas = allQuotas.filter { $0.displayStyle == .ring }
        for (idx, quota) in ringQuotas.enumerated() {
            let keys: [String]
            if column.title.contains("Claude") {
                switch idx {
                case 0: keys = ["세션 초기화"]
                case 1: keys = column.tertiaryQuota != nil ? ["Fable 초기화"] : ["주간 초기화"]
                case 2: keys = ["주간 초기화"]
                default: keys = []
                }
            } else if column.title.contains("Codex") && quota.displayStyle == .ring {
                keys = ["주간 초기화"]
            } else {
                keys = []
            }
            if let row = column.allRows.first(where: { row in keys.contains(where: { row.label.contains($0) }) }),
               !row.value.isEmpty {
                labels.insert(row.label)
            }
        }
        return labels
    }

    private func isShownInTopSummary(_ row: UsagePanelRow) -> Bool {
        guard row.action == nil else { return false }
        if shownResetLabels.contains(row.label) {
            return true
        }
        let ringQuotas = allQuotas.filter { $0.displayStyle == .ring }
        if ringQuotas.contains(where: { ($0.caption == row.label || row.label == "\($0.caption) 잔여율") && $0.percentText == row.value }) {
            return true
        }
        let prominentQuotas = allQuotas.filter { $0.displayStyle == .prominentValue }
        if prominentQuotas.contains(where: { $0.caption == row.label && $0.percentText == row.value }) {
            return true
        }
        if column.title.contains("Codex") && prominentQuotas.isEmpty && row.label.contains("남은 크레딧") {
            return true
        }
        return false
    }

    private var filteredRowGroups: [UsagePanelRowGroup] {
        column.rowGroups.compactMap { group in
            let rows = group.rows.filter { !isShownInTopSummary($0) }
            guard !rows.isEmpty else { return nil }
            return UsagePanelRowGroup(title: group.title, rows: rows)
        }
    }

    private var primarySubtitle: String? {
        column.accountLines.first
    }

    private var remainingAccountLines: [String] {
        Array(column.accountLines.dropFirst())
    }

    private var hasExtraDetails: Bool {
        !remainingAccountLines.isEmpty
            || !filteredRowGroups.isEmpty
            || (!column.statusLines.isEmpty && !hasErrorStatus)
    }

    private func isUnknownPercent(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "?" || trimmed == "-" || trimmed == "—" || trimmed == "미확인" || trimmed == "알 수 없음"
    }

    var body: some View {
        let ringQuotas = allQuotas.filter { $0.displayStyle == .ring }
        let prominentQuotas = allQuotas.filter { $0.displayStyle == .prominentValue }
        let codexCreditRow: UsagePanelRow? = (column.title.contains("Codex") && prominentQuotas.isEmpty)
            ? column.allRows.first(where: { $0.label.contains("남은 크레딧") })
            : nil
        let trend = InlineTrendSeriesData.loadNAS(
            serviceID: nasServiceID,
            accentColor: Color(nsColor: column.accentColor)
        )

        VStack(alignment: .leading, spacing: 12) {
            InlineCardHeaderView(
                iconKind: iconKind,
                title: column.title,
                subtitle: primarySubtitle,
                trailingText: column.refreshLine
            )

            if hasErrorStatus && !column.statusLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(column.statusLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color(nsColor: column.statusColor))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !ringQuotas.isEmpty || !prominentQuotas.isEmpty || codexCreditRow != nil {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(ringQuotas.enumerated()), id: \.offset) { idx, quota in
                        InlineMetricTileView(
                            caption: quota.caption,
                            valueText: quota.percentText,
                            accentColor: Color(nsColor: quota.color),
                            fraction: quota.fraction,
                            resetHint: resetHint(for: quota, at: idx),
                            isUnknown: isUnknownPercent(quota.percentText)
                        )
                    }
                    ForEach(Array(prominentQuotas.enumerated()), id: \.offset) { _, quota in
                        InlineMetricTileView(
                            caption: quota.caption,
                            valueText: quota.percentText,
                            accentColor: .primary,
                            fraction: nil,
                            resetHint: nil,
                            isUnknown: isUnknownPercent(quota.percentText)
                        )
                    }
                    if let creditRow = codexCreditRow {
                        InlineMetricTileView(
                            caption: creditRow.label,
                            valueText: formattedCreditValue(creditRow.value),
                            accentColor: .primary,
                            fraction: nil,
                            resetHint: creditRow.detail,
                            isUnknown: isUnknownPercent(creditRow.value)
                        )
                    }
                }
            }

            if hasExtraDetails {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(remainingAccountLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.httMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(filteredRowGroups.enumerated()), id: \.offset) { _, group in
                        ForEach(Array(group.rows.enumerated()), id: \.offset) { _, row in
                            InlineMetricRowView(row: row)
                        }
                    }
                    if !hasErrorStatus {
                        ForEach(Array(column.statusLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11))
                                .foregroundStyle(.httMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            Divider()
            InlineTrendChartView(trend: trend, title: "24시간 소비")
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.httCard)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct InlineGeminiAccountCard: View {
    let account: InlineGeminiAccountData

    private func displayCaption(for quota: UsagePanelQuota) -> String {
        let cleaned = quota.caption
            .replacingOccurrences(of: "본 ", with: "")
            .replacingOccurrences(of: "부 ", with: "")
            .replacingOccurrences(of: "3 ", with: "")
        return cleaned.isEmpty ? quota.caption : cleaned
    }

    private func isUnknownPercent(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "?" || trimmed == "-" || trimmed == "—" || trimmed == "미확인" || trimmed == "알 수 없음"
    }

    private var subtitleText: String {
        if let line = account.accountLine, !line.isEmpty {
            let clean = line
                .replacingOccurrences(of: "본계정 ", with: "")
                .replacingOccurrences(of: "부계정 ", with: "")
                .replacingOccurrences(of: "제2계정 ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && clean != account.accountTitle {
                return "\(account.accountTitle) · \(clean)"
            }
        }
        return account.accountTitle
    }

    var body: some View {
        let accent = Color(nsColor: account.accentColor)
        let trend: InlineTrendSeriesData = {
            if let serviceID = account.serviceID {
                return InlineTrendSeriesData.loadNAS(serviceID: serviceID, accentColor: accent)
            }
            return InlineTrendSeriesData(
                samples: [],
                segmentKeys: nil,
                gapSeconds: 900,
                accentColor: accent,
                emptyMessage: "기록 없음"
            )
        }()

        VStack(alignment: .leading, spacing: 12) {
            InlineCardHeaderView(
                iconKind: .gemini(color: account.accentColor),
                title: "Gemini",
                subtitle: subtitleText,
                trailingText: account.refreshLine
            )

            if !account.statusLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(account.statusLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color(nsColor: account.statusColor))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !account.quotas.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(account.quotas.enumerated()), id: \.offset) { idx, quota in
                        let hint = idx < account.resetHints.count ? account.resetHints[idx] : nil
                        InlineMetricTileView(
                            caption: displayCaption(for: quota),
                            valueText: quota.percentText,
                            accentColor: accent,
                            fraction: quota.fraction,
                            resetHint: hint,
                            isUnknown: isUnknownPercent(quota.percentText)
                        )
                    }
                }
            }

            if !account.extraRows.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(account.extraRows.enumerated()), id: \.offset) { _, row in
                        InlineMetricRowView(row: row)
                    }
                }
            }

            Spacer(minLength: 0)

            Divider()
            InlineTrendChartView(trend: trend, title: "24시간 소비")
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.httCard)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct InlineTrendChartView: View {
    let trend: InlineTrendSeriesData
    let title: String

    private static let windowDuration: TimeInterval = 24 * 60 * 60

    private static func formatPercent(_ value: Double) -> String {
        if value <= 0 { return "0%" }
        var formatted = String(format: "%.2f", value)
        while formatted.hasSuffix("0") {
            formatted.removeLast()
        }
        if formatted.hasSuffix(".") {
            formatted.removeLast()
        }
        return "\(formatted)%"
    }

    var body: some View {
        let now = Date()
        let windowStart = now.addingTimeInterval(-Self.windowDuration)
        let paired: [(sample: UsageConsumptionSample, segment: Int?)] = trend.samples.enumerated().compactMap { index, sample in
            guard sample.at >= windowStart && sample.at <= now.addingTimeInterval(300) else { return nil }
            let segment = (trend.segmentKeys != nil && index < trend.segmentKeys!.count) ? trend.segmentKeys![index] : nil
            return (sample: sample, segment: segment)
        }
        let earliest = paired.map { $0.sample.at }.min() ?? windowStart
        let buckets = UsageTrendBucketing.buckets(
            paired,
            gap: trend.gapSeconds,
            now: now,
            windowStart: windowStart,
            earliest: earliest
        )
        let peak = buckets.map(\.amount).filter { $0.isFinite && $0 > 0 }.max() ?? 0
        let yMax = peak > 0 ? peak : 1.0
        let runs = UsageTrendBucketing.runs(buckets, gap: trend.gapSeconds)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.httMuted)
                Spacer(minLength: 4)
                Text(buckets.isEmpty
                    ? trend.emptyMessage
                    : "최대 \(Self.formatPercent(peak)) · \(buckets.count)구간")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.httMuted)
            }

            if buckets.isEmpty {
                Text(trend.emptyMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.httMuted)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .center)
            } else {
                GeometryReader { proxy in
                    let width = max(1, proxy.size.width)
                    let height = max(1, proxy.size.height)

                    ZStack {
                        Path { path in
                            for step in [0.0, 0.5, 1.0] {
                                let lineY = height * CGFloat(step)
                                path.move(to: CGPoint(x: 0, y: lineY))
                                path.addLine(to: CGPoint(x: width, y: lineY))
                            }
                        }
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)

                        ForEach(Array(runs.enumerated()), id: \.offset) { _, run in
                            let pts: [(point: CGPoint, isEdge: Bool, isPositive: Bool)] = run.map { bucket in
                                let fractionX = min(max(now.timeIntervalSince(bucket.midpoint) / Self.windowDuration, 0), 1)
                                let fractionY = min(max(bucket.amount, 0) / yMax, 1)
                                return (
                                    point: CGPoint(
                                        x: CGFloat(fractionX) * width,
                                        y: height - CGFloat(fractionY) * height
                                    ),
                                    isEdge: bucket.isEdge,
                                    isPositive: bucket.amount > 0
                                )
                            }
                            let completePts = pts.filter { !$0.isEdge }.map(\.point)

                            if completePts.count >= 2, let head = completePts.first, let tail = completePts.last {
                                Path { path in
                                    path.move(to: head)
                                    for pt in completePts.dropFirst() {
                                        path.addLine(to: pt)
                                    }
                                    path.addLine(to: CGPoint(x: tail.x, y: height))
                                    path.addLine(to: CGPoint(x: head.x, y: height))
                                    path.closeSubpath()
                                }
                                .fill(
                                    LinearGradient(
                                        colors: [trend.accentColor.opacity(0.18), trend.accentColor.opacity(0.015)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                            }

                            if pts.count >= 2 {
                                ForEach(0..<(pts.count - 1), id: \.self) { index in
                                    let newer = pts[index]
                                    let older = pts[index + 1]
                                    Path { path in
                                        path.move(to: newer.point)
                                        path.addLine(to: older.point)
                                    }
                                    .stroke(
                                        trend.accentColor,
                                        style: (newer.isEdge || older.isEdge)
                                            ? StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [3, 2.5])
                                            : StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                                    )
                                }
                            }

                            ForEach(Array(pts.enumerated()), id: \.offset) { _, pt in
                                if pt.isEdge && pt.isPositive {
                                    Circle()
                                        .stroke(trend.accentColor, lineWidth: 1.4)
                                        .frame(width: 4.5, height: 4.5)
                                        .position(x: pt.point.x, y: pt.point.y)
                                } else if pt.isPositive || pts.count == 1 {
                                    Circle()
                                        .fill(trend.accentColor)
                                        .frame(width: 4.5, height: 4.5)
                                        .position(x: pt.point.x, y: pt.point.y)
                                }
                            }
                        }
                    }
                }
                .frame(height: 52)
            }

            HStack(spacing: 4) {
                Text("지금")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.httMuted)
                Spacer(minLength: 4)
                Text("24시간 전")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.httMuted)
            }
        }
    }
}

private struct InlineMetricRowView: View {
    let row: UsagePanelRow
    var valueOverride: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.httMuted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(valueOverride ?? row.value)
                    .font(.system(size: 11.5, weight: row.isEmphasized ? .semibold : .medium).monospacedDigit())
                    .foregroundColor(row.valueColor.map { Color(nsColor: $0) } ?? .primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let action = row.action {
                    Button(action.title) { action.handler() }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .accessibilityLabel(action.accessibilityLabel)
                }
            }
            if let detail = row.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.httMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.accessibilityLabel)
    }
}

private struct InlineExaoneCard: View {
    let snapshot: EXAONEQuotaSnapshot?
    let samples: [UsageConsumptionSample]

    private let accentColor = Color(nsColor: UsageBrandColors.exaone)

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.unitsStyle = .full
        return formatter
    }()

    private static func formattedDecimal(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private static func resetDateTimeTitle(_ date: Date, now: Date) -> String {
        let calendar = Calendar.autoupdatingCurrent
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.timeZone = .autoupdatingCurrent
        let dayDiff = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        if dayDiff == 0 {
            formatter.dateFormat = "HH:mm"
        } else if dayDiff == 1 {
            formatter.dateFormat = "'내일' HH:mm"
        } else if dayDiff == 2 {
            formatter.dateFormat = "'모레' HH:mm"
        } else {
            formatter.dateFormat = "MM/dd(E) HH:mm"
        }
        return formatter.string(from: date)
    }

    var body: some View {
        let now = Date()
        let isExpired = snapshot?.isExpired(at: now) ?? false
        let remainingFraction: Double? = {
            guard let snapshot, snapshot.total > 0 else { return nil }
            return min(max(Double(snapshot.left) / Double(snapshot.total), 0), 1)
        }()
        let percentText: String = {
            guard let percentInt = snapshot?.remainingPercentInt() else { return "—" }
            return "\(percentInt)%"
        }()
        let timestampText: String = {
            guard let snapshot else { return "미수집" }
            return "업데이트 \(Self.relativeFormatter.localizedString(for: snapshot.observedAt, relativeTo: now))"
        }()
        let sinceText = snapshot.flatMap { CompactExaoneCardView.sinceObservedText($0.sinceObserved) }
        let resetText: String? = {
            guard let snapshot else { return "수집된 정보 없음" }
            return snapshot.validUntil.map {
                "\(Self.resetDateTimeTitle($0, now: now))\(isExpired ? " (만료)" : "")"
            } ?? "초기화 정보 없음"
        }()

        VStack(alignment: .leading, spacing: 12) {
            InlineCardHeaderView(
                iconKind: .exaone,
                title: "EXAONE",
                subtitle: isExpired ? "유효 기한 만료" : "일일 요청 한도",
                subtitleColor: isExpired ? Color(nsColor: CCMBColors.warn) : nil,
                trailingText: timestampText
            )

            HStack(alignment: .top, spacing: 12) {
                InlineMetricTileView(
                    caption: "일일 남음",
                    valueText: percentText,
                    accentColor: isExpired ? Color(nsColor: CCMBColors.warn) : accentColor,
                    fraction: remainingFraction,
                    resetHint: resetText,
                    isUnknown: snapshot == nil
                )
                InlineMetricTileView(
                    caption: "남은 요청",
                    valueText: snapshot.map { Self.formattedDecimal($0.left) } ?? "—",
                    accentColor: isExpired ? Color(nsColor: CCMBColors.warn) : accentColor,
                    fraction: nil,
                    resetHint: snapshot.map { "/ \(Self.formattedDecimal($0.total))건" },
                    isUnknown: snapshot == nil
                )
            }

            if let sinceText, !sinceText.isEmpty {
                Divider()
                Text(sinceText)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.httMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            Divider()
            InlineExaoneTrendChart(samples: samples, accentColor: accentColor)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.httCard)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct InlineExaoneTrendChart: View {
    let samples: [UsageConsumptionSample]
    let accentColor: Color

    private static let windowDuration: TimeInterval = 24 * 60 * 60

    private static func formattedDecimal(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    var body: some View {
        let now = Date()
        let windowStart = now.addingTimeInterval(-Self.windowDuration)
        let recentSamples = samples
            .filter { $0.at >= windowStart && $0.at <= now.addingTimeInterval(300) }
            .sorted { $0.at < $1.at }
        let peak = recentSamples.map { max(0, $0.amount) }.max() ?? 0
        let yMax = max(1, peak)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("24시간 요청 사용량")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.httMuted)
                Spacer(minLength: 4)
                Text(recentSamples.isEmpty
                    ? "기록 없음"
                    : "최대 \(Self.formattedDecimal(Int(ceil(peak))))건 · \(recentSamples.count)건")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.httMuted)
            }

            if recentSamples.isEmpty {
                Text("기록 없음")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.httMuted)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .center)
            } else {
                GeometryReader { proxy in
                    let width = max(1, proxy.size.width)
                    let height = max(1, proxy.size.height)
                    let points: [CGPoint] = recentSamples.map { sample in
                        let fractionX = min(max(now.timeIntervalSince(sample.at) / Self.windowDuration, 0), 1)
                        let fractionY = min(max(sample.amount, 0) / yMax, 1)
                        return CGPoint(
                            x: CGFloat(fractionX) * width,
                            y: height - CGFloat(fractionY) * height
                        )
                    }

                    ZStack {
                        Path { path in
                            for step in [0.0, 0.5, 1.0] {
                                let lineY = height * CGFloat(step)
                                path.move(to: CGPoint(x: 0, y: lineY))
                                path.addLine(to: CGPoint(x: width, y: lineY))
                            }
                        }
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)

                        if points.count >= 2 {
                            Path { path in
                                path.move(to: points[0])
                                for point in points.dropFirst() {
                                    path.addLine(to: point)
                                }
                            }
                            .stroke(
                                accentColor,
                                style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round, dash: [4, 3])
                            )
                        }

                        ForEach(Array(points.enumerated()), id: \.offset) { _, point in
                            Circle()
                                .fill(accentColor)
                                .frame(width: 4.5, height: 4.5)
                                .position(x: point.x, y: point.y)
                        }
                    }
                }
                .frame(height: 52)
            }

            HStack {
                Text("지금")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.httMuted)
                Spacer(minLength: 4)
                Text("24시간 전")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.httMuted)
            }
        }
    }
}

private struct InlineMaxRelayCard: View {
    let state: MaxRelayDisplayState

    private let accentColor = Color(nsColor: CCMBDashPalette.maxRelay)

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.unitsStyle = .full
        return formatter
    }()

    private static func formattedDecimal(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    var body: some View {
        let now = Date()
        let snapshot = state.snapshot
        let runningText = snapshot.map { "\(Self.formattedDecimal($0.running))건" } ?? "—"
        let todayText = snapshot.map { "\(Self.formattedDecimal($0.today))건" } ?? "—"
        let rateText = snapshot?.successRatePercent.map { "\($0)%" } ?? "—"
        let trailingTime: String? = {
            if case .connected(_, let fetchedAt) = state {
                return "업데이트 \(Self.relativeFormatter.localizedString(for: fetchedAt, relativeTo: now))"
            }
            return nil
        }()

        VStack(alignment: .leading, spacing: 12) {
            InlineCardHeaderView(
                iconKind: .maxRelay,
                title: "Max Relay",
                subtitle: state.statusTitle,
                subtitleColor: statusForeground,
                trailingText: trailingTime
            )

            switch state {
            case .invalidConfig(let reason), .disconnected(let reason):
                Text(reason)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(nsColor: CCMBColors.warn))
                    .fixedSize(horizontal: false, vertical: true)
            case .unconfigured:
                Text("Max Relay 설정이 없습니다")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.httMuted)
                    .fixedSize(horizontal: false, vertical: true)
            case .idle, .loading, .connected:
                EmptyView()
            }

            HStack(alignment: .top, spacing: 12) {
                InlineMetricTileView(
                    caption: "진행 중",
                    valueText: runningText,
                    accentColor: accentColor,
                    isUnknown: snapshot == nil
                )
                InlineMetricTileView(
                    caption: "오늘 처리",
                    valueText: todayText,
                    accentColor: accentColor,
                    isUnknown: snapshot == nil
                )
                InlineMetricTileView(
                    caption: "오늘 성공률",
                    valueText: rateText,
                    accentColor: accentColor,
                    isUnknown: snapshot?.successRatePercent == nil
                )
            }

            Spacer(minLength: 0)

            Divider()
            InlineMaxRelayTrendChart(state: state, accentColor: accentColor, now: now)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.httCard)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var statusForeground: Color {
        switch state {
        case .connected:
            return accentColor
        case .invalidConfig, .disconnected:
            return Color(nsColor: CCMBColors.warn)
        case .idle, .loading, .unconfigured:
            return Color(nsColor: CCMBDashPalette.muted)
        }
    }
}

private struct InlineMaxRelayTrendChart: View {
    let state: MaxRelayDisplayState
    let accentColor: Color
    let now: Date

    private static let windowDuration: TimeInterval = 24 * 60 * 60

    var body: some View {
        let samples = MaxRelayHistory.samples(from: state.snapshot, now: now)
        let windowStart = now.addingTimeInterval(-Self.windowDuration)
        let paired: [(sample: UsageConsumptionSample, segment: Int?)] = samples.map { ($0, nil) }
        let earliest = samples.map(\.at).min() ?? windowStart
        let buckets = UsageTrendBucketing.buckets(
            paired,
            gap: 3_600,
            now: now,
            windowStart: windowStart,
            earliest: earliest
        )
        let peak = buckets.map(\.amount).filter { $0.isFinite && $0 > 0 }.max() ?? 0
        let yMax = peak > 0 ? peak : 1.0
        let runs = UsageTrendBucketing.runs(buckets, gap: 3_600)

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("24시간 처리 건수")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.httMuted)
                Spacer(minLength: 4)
                Text(buckets.isEmpty
                    ? (state.snapshot == nil ? "미연결" : "기록 없음")
                    : "최대 \(Int(ceil(peak)))건")
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(.httMuted)
            }

            if buckets.isEmpty {
                Text(emptyMessage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.httMuted)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .center)
            } else {
                GeometryReader { proxy in
                    let width = max(1, proxy.size.width)
                    let height = max(1, proxy.size.height)

                    ZStack {
                        Path { path in
                            for step in [0.0, 0.5, 1.0] {
                                let lineY = height * CGFloat(step)
                                path.move(to: CGPoint(x: 0, y: lineY))
                                path.addLine(to: CGPoint(x: width, y: lineY))
                            }
                        }
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)

                        ForEach(Array(runs.enumerated()), id: \.offset) { _, run in
                            let pts: [(point: CGPoint, isEdge: Bool, isPositive: Bool)] = run.map { bucket in
                                let fractionX = min(max(now.timeIntervalSince(bucket.midpoint) / Self.windowDuration, 0), 1)
                                let fractionY = min(max(bucket.amount, 0) / yMax, 1)
                                return (
                                    point: CGPoint(
                                        x: CGFloat(fractionX) * width,
                                        y: height - CGFloat(fractionY) * height
                                    ),
                                    isEdge: bucket.isEdge,
                                    isPositive: bucket.amount > 0
                                )
                            }
                            let completePts = pts.filter { !$0.isEdge }.map(\.point)

                            if completePts.count >= 2, let head = completePts.first, let tail = completePts.last {
                                Path { path in
                                    path.move(to: head)
                                    for pt in completePts.dropFirst() {
                                        path.addLine(to: pt)
                                    }
                                    path.addLine(to: CGPoint(x: tail.x, y: height))
                                    path.addLine(to: CGPoint(x: head.x, y: height))
                                    path.closeSubpath()
                                }
                                .fill(
                                    LinearGradient(
                                        colors: [accentColor.opacity(0.20), accentColor.opacity(0.015)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                            }

                            if pts.count >= 2 {
                                ForEach(0..<(pts.count - 1), id: \.self) { index in
                                    let newer = pts[index]
                                    let older = pts[index + 1]
                                    Path { path in
                                        path.move(to: newer.point)
                                        path.addLine(to: older.point)
                                    }
                                    .stroke(
                                        accentColor,
                                        style: (newer.isEdge || older.isEdge)
                                            ? StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [3, 2.5])
                                            : StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round)
                                    )
                                }
                            }

                            ForEach(Array(pts.enumerated()), id: \.offset) { _, pt in
                                if pt.isEdge && pt.isPositive {
                                    Circle()
                                        .stroke(accentColor, lineWidth: 1.4)
                                        .frame(width: 4.5, height: 4.5)
                                        .position(x: pt.point.x, y: pt.point.y)
                                } else if pt.isPositive {
                                    Circle()
                                        .fill(accentColor)
                                        .frame(width: 4.5, height: 4.5)
                                        .position(x: pt.point.x, y: pt.point.y)
                                }
                            }
                        }
                    }
                }
                .frame(height: 52)
            }

            HStack {
                Text("지금")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.httMuted)
                Spacer(minLength: 4)
                Text("24시간 전")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.httMuted)
            }
        }
    }

    private var emptyMessage: String {
        switch state {
        case .idle, .loading:
            return "확인 중"
        case .unconfigured:
            return "설정 없음"
        case .invalidConfig:
            return "설정 오류"
        case .disconnected:
            return "연결 끊김"
        case .connected:
            return "기록 없음"
        }
    }
}
