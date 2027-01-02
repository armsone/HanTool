import AppKit
import HTTThemeCore

/// Color palette and style tokens for the iPhone-style light dashboard.
enum CCMBDashPalette {
    static var canvasTop: NSColor { UsagePanelThemeStore.current.palette.bg }
    static var canvasBottom: NSColor { canvasTop }
    static var cardBackground: NSColor { UsagePanelThemeStore.current.palette.card }
    static var ink: NSColor { UsagePanelThemeStore.current.palette.text }
    static var muted: NSColor { UsagePanelThemeStore.current.palette.muted }
    static var track: NSColor { UsagePanelThemeStore.current.palette.surface2 }
    static var divider: NSColor { UsagePanelThemeStore.current.palette.border }
    static var codexIconBg: NSColor {
        UsagePanelThemeStore.current.isDark ? UsagePanelThemeStore.current.palette.surface2 : UsagePanelThemeStore.current.palette.text
    }

    static let codex = UsageBrandColors.codex
    static let claude = UsageBrandColors.claude
    static let fable = UsageBrandColors.claudeFable
    static let geminiMain = UsageBrandColors.geminiMainAccount
    static let geminiSecond = UsageBrandColors.geminiSecondAccount
    static let exaone = UsageBrandColors.exaone
    static let maxRelay = NSColor(srgbRed: 0.90, green: 0.68, blue: 0.08, alpha: 1.0)
    static let cardRadius: CGFloat = 8.0
}
/// Thin horizontal remaining fill bar (height 7pt, rounded capsule).
@MainActor
final class CompactQuotaFillBar: NSView {
    var remainingPercent: Double? = nil {
        didSet { needsDisplay = true }
    }
    var tint: NSColor = CCMBDashPalette.codex {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let radius = bounds.height / 2
        let trackPath = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        CCMBDashPalette.track.setFill()
        trackPath.fill()

        guard let remaining = remainingPercent else { return }
        let fraction = min(max(remaining / 100.0, 0.0), 1.0)
        guard fraction > 0 else { return }
        let fillWidth = max(bounds.height, bounds.width * CGFloat(fraction))
        let fillRect = NSRect(x: bounds.minX, y: bounds.minY, width: fillWidth, height: bounds.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
        tint.setFill()
        fillPath.fill()
        CCMBColors.strokeBarEdge(fillPath)
    }
}

/// 36pt rounded square service identity icon drawn with AppKit vector primitives.
@MainActor
final class CompactServiceIconView: NSView {
    enum IconKind {
        case codex
        case claude
        case gemini(color: NSColor)
        case exaone
        case maxRelay
    }

    var kind: IconKind = .codex {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 0, bounds.height > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let radius = bounds.width * 0.26
        let bgPath = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)

        switch kind {
        case .codex:
            CCMBDashPalette.codexIconBg.setFill()
            bgPath.fill()

            let w = bounds.width
            let h = bounds.height
            let teal = NSColor.htt(HTTProviderColors.codexSpark)
            teal.setStroke()

            let chevron = NSBezierPath()
            chevron.lineWidth = w * 0.085
            chevron.lineCapStyle = .round
            chevron.lineJoinStyle = .round
            chevron.move(to: NSPoint(x: w * 0.25, y: h * 0.33))
            chevron.line(to: NSPoint(x: w * 0.46, y: h * 0.50))
            chevron.line(to: NSPoint(x: w * 0.25, y: h * 0.67))
            chevron.stroke()

            let underscore = NSBezierPath()
            underscore.lineWidth = w * 0.085
            underscore.lineCapStyle = .round
            underscore.move(to: NSPoint(x: w * 0.54, y: h * 0.68))
            underscore.line(to: NSPoint(x: w * 0.76, y: h * 0.68))
            underscore.stroke()

        case .claude:
            CCMBDashPalette.claude.setFill()
            bgPath.fill()

            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            let unit = bounds.width
            let rays = 12
            NSColor.white.setStroke()
            for index in 0..<rays {
                let angle = Double(index) / Double(rays) * 2 * .pi
                let outer = (index % 2 == 0 ? 0.31 : 0.25) * unit
                let inner = 0.08 * unit
                let ray = NSBezierPath()
                ray.lineWidth = unit * 0.05
                ray.lineCapStyle = .round
                ray.move(to: NSPoint(x: center.x + CGFloat(cos(angle)) * inner, y: center.y + CGFloat(sin(angle)) * inner))
                ray.line(to: NSPoint(x: center.x + CGFloat(cos(angle)) * outer, y: center.y + CGFloat(sin(angle)) * outer))
                ray.stroke()
            }

        case .gemini(let color):
            UsagePanelThemeStore.current.palette.surface.setFill()
            bgPath.fill()

            if let image = CompactServiceIconView.geminiSparkleLogo {
                NSGraphicsContext.saveGraphicsState()
                bgPath.addClip()
                let imgSize = image.size
                let drawRect: NSRect
                if imgSize.width > 0 && imgSize.height > 0 {
                    let scale = min(bounds.width / imgSize.width, bounds.height / imgSize.height)
                    let w = imgSize.width * scale
                    let h = imgSize.height * scale
                    drawRect = NSRect(
                        x: bounds.minX + (bounds.width - w) / 2.0,
                        y: bounds.minY + (bounds.height - h) / 2.0,
                        width: w,
                        height: h
                    )
                } else {
                    drawRect = bounds
                }
                image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                NSGraphicsContext.restoreGraphicsState()
            }

            let strokeWidth: CGFloat = 1.5
            let borderRect = bounds.insetBy(dx: strokeWidth / 2.0, dy: strokeWidth / 2.0)
            let borderPath = NSBezierPath(
                roundedRect: borderRect,
                xRadius: max(0, radius - strokeWidth / 2.0),
                yRadius: max(0, radius - strokeWidth / 2.0)
            )
            borderPath.lineWidth = strokeWidth
            color.setStroke()
            borderPath.stroke()

        case .exaone:
            CCMBDashPalette.exaone.setFill()
            bgPath.fill()

            let mark = "EX" as NSString
            let font = NSFont.systemFont(ofSize: bounds.width * 0.39, weight: .heavy)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white
            ]
            let size = mark.size(withAttributes: attrs)
            mark.draw(
                at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                withAttributes: attrs
            )

        case .maxRelay:
            CCMBDashPalette.maxRelay.setFill()
            bgPath.fill()

            let mark = "맥스" as NSString
            let font = NSFont.systemFont(ofSize: bounds.width * 0.37, weight: .heavy)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white
            ]
            let size = mark.size(withAttributes: attrs)
            mark.draw(
                at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                withAttributes: attrs
            )
        }
    }

    private static let geminiSparkleLogo: NSImage? = {
        if let bundleURL = Bundle.main.url(forResource: "GeminiLogo", withExtension: "png"),
           let image = NSImage(contentsOf: bundleURL) {
            return image
        }
        if let image = NSImage(named: "GeminiLogo") {
            return image
        }
        return nil
    }()
}

/// A single quota column (e.g. 세션, 주간, 페이블) displaying label, big 24pt colored %, and reset time.
@MainActor
final class CompactQuotaMetricColumnView: NSView {
    private let labelField: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 12)
        field.textColor = CCMBDashPalette.muted
        field.alignment = .center
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }()
    private let valueField: NSTextField = {
        let field = NSTextField(labelWithString: "—")
        field.font = .monospacedDigitSystemFont(ofSize: 24, weight: .bold)
        field.alignment = .center
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }()
    private let resetField: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .monospacedDigitSystemFont(ofSize: 9, weight: .regular)
        field.textColor = CCMBDashPalette.muted
        field.alignment = .center
        field.maximumNumberOfLines = 2
        field.lineBreakMode = .byWordWrapping
        field.usesSingleLineMode = false
        return field
    }()
    private let bar = CompactQuotaFillBar()

    private var rawColor: NSColor = CCMBDashPalette.ink

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bar.isHidden = true
        addSubview(labelField)
        addSubview(valueField)
        addSubview(bar)
        addSubview(resetField)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    static func formatResetDisplay(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("\n") { return trimmed }
        guard trimmed.contains(":") else { return trimmed }
        let parts = trimmed.components(separatedBy: " ").filter { !$0.isEmpty }
        if parts.count >= 2 {
            let datePart = parts.dropLast().joined(separator: " ")
            let timePart = parts.last!
            return "\(datePart)\n\(timePart)"
        }
        return trimmed
    }

    func apply(
        label: String,
        value: String,
        color: NSColor,
        reset: String,
        barPercent: Double? = nil,
        showsBar: Bool = false
    ) {
        rawColor = color
        labelField.stringValue = label
        valueField.stringValue = value
        let fontSize: CGFloat = value.count >= 6 ? 16 : (value.count >= 5 ? 18 : 20)
        valueField.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
        valueField.textColor = CCMBColors.series(color)
        bar.isHidden = !showsBar
        bar.remainingPercent = barPercent
        bar.tint = color
        resetField.stringValue = Self.formatResetDisplay(reset)
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func draw(_ dirtyRect: NSRect) {
        labelField.textColor = CCMBDashPalette.muted
        valueField.textColor = CCMBColors.series(rawColor)
        resetField.textColor = CCMBDashPalette.muted
        super.draw(dirtyRect)
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        labelField.frame = NSRect(x: 0, y: 0, width: w, height: 13)
        valueField.frame = NSRect(x: 0, y: 13, width: w, height: 22)
        bar.frame = NSRect(x: 6, y: 36, width: max(0, w - 12), height: 4)
        resetField.frame = NSRect(x: 0, y: bar.isHidden ? 36 : 43, width: w, height: 26)
    }
}

/// Base white rounded card (16pt radius) with an AppKit chart plot view at bottom.
@MainActor
class CompactAccountCardBaseView: NSView {
    static let cardRadius: CGFloat = CCMBDashPalette.cardRadius
    let iconView = CompactServiceIconView()
    let titleLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 18, weight: .bold)
        field.textColor = CCMBDashPalette.ink
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }()
    let accountLabel: NSTextField = {
        let field = NSTextField(labelWithString: "")
        field.font = .systemFont(ofSize: 12)
        field.textColor = CCMBDashPalette.muted
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        return field
    }()
    let noticeLabel: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 10)
        field.textColor = CCMBDashPalette.muted
        field.isHidden = true
        return field
    }()
    let plotView = UsageTrendPlotView()

    var hasNotice: Bool { !noticeLabel.isHidden && !(noticeLabel.stringValue.isEmpty) }

    /// Notice row every card reserves in the grid, so plots line up; 0 = own notice only.
    var reservedNoticeHeight: CGFloat = 0 {
        didSet { if reservedNoticeHeight != oldValue { needsLayout = true } }
    }

    /// 14pt for one line; longer messages wrap instead of clipping.
    var noticeHeight: CGFloat {
        guard hasNotice, let cell = noticeLabel.cell else { return 0 }
        let width = CompactDashboardView.viewWidth - CompactDashboardView.sidePadding * 2 - 24
        let measured = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1_000)).height
        return max(14, ceil(measured))
    }

    fileprivate func layoutNoticeAndPlot() {
        let own = noticeHeight
        if own > 0 {
            noticeLabel.frame = NSRect(x: 12, y: 76, width: bounds.width - 24, height: own)
        }
        let plotY = 76 + max(own, reservedNoticeHeight)
        plotView.frame = NSRect(x: 6, y: plotY, width: bounds.width - 12, height: max(1, bounds.height - plotY - 3))
    }

    private var rawColor: NSColor = CCMBDashPalette.ink

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        plotView.customPlotHeight = 38
        plotView.showsAxisLabels = false
        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(accountLabel)
        addSubview(plotView)
        addSubview(noticeLabel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        titleLabel.textColor = CCMBDashPalette.ink
        accountLabel.textColor = CCMBDashPalette.muted
        super.draw(dirtyRect)
        let cardPath = NSBezierPath(roundedRect: bounds, xRadius: Self.cardRadius, yRadius: Self.cardRadius)
        CCMBDashPalette.cardBackground.setFill()
        cardPath.fill()
        if BKStyleTokens.isAccentTheme {
            NSGraphicsContext.saveGraphicsState()
            cardPath.addClip()
            BKStyleTokens.structureHairline.setFill()
            NSBezierPath(rect: NSRect(
                x: Self.cardRadius / 2,
                y: 0.5,
                width: bounds.width - Self.cardRadius,
                height: 1
            )).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        BKStyleTokens.cardRim.setStroke()
        cardPath.lineWidth = 1
        cardPath.stroke()
    }
}

/// Codex Card: 139pt target height.
/// Quota row (weekly % + bar), 3-col stats (토큰 integer / 리셋권 count / 만료 dates), 24h plot.
@MainActor
final class CompactCodexCardView: CompactAccountCardBaseView {
    private let quotaColumn = CompactQuotaMetricColumnView()
    private let quotaBar = CompactQuotaFillBar()
    private let tokenLabel: NSTextField = {
        let field = NSTextField(labelWithString: "토큰")
        field.font = .systemFont(ofSize: 12)
        field.textColor = CCMBDashPalette.muted
        field.alignment = .center
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }()
    private let tokenValue: NSTextField = {
        let field = NSTextField(labelWithString: "—")
        field.font = .monospacedDigitSystemFont(ofSize: 16, weight: .bold)
        field.textColor = CCMBDashPalette.ink
        field.alignment = .center
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }()
    private let voucherLabel: NSTextField = {
        let field = NSTextField(labelWithString: "리셋권")
        field.font = .systemFont(ofSize: 12)
        field.textColor = CCMBDashPalette.muted
        field.alignment = .center
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }()
    private let voucherValue: NSTextField = {
        let field = NSTextField(labelWithString: "—")
        field.font = .monospacedDigitSystemFont(ofSize: 20, weight: .bold)
        field.textColor = CCMBColors.series(CCMBDashPalette.codex)
        field.alignment = .center
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }()
    private let expiryLabel: NSTextField = {
        let field = NSTextField(labelWithString: "리셋권 만료")
        field.font = .systemFont(ofSize: 12)
        field.textColor = CCMBDashPalette.muted
        field.alignment = .center
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byClipping
        return field
    }()
    private let expiryValue: NSTextField = {
        let field = NSTextField(labelWithString: "—")
        field.font = .monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)
        field.textColor = CCMBDashPalette.muted
        field.alignment = .center
        field.maximumNumberOfLines = 2
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = false
        return field
    }()
    private let statDivider1 = NSView()
    private let statDivider2 = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.kind = .codex
        titleLabel.stringValue = "Codex"
        accountLabel.stringValue = "본계정"

        quotaBar.tint = CCMBDashPalette.codex
        addSubview(quotaColumn)
        addSubview(quotaBar)

        statDivider1.wantsLayer = true
        statDivider1.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        statDivider2.wantsLayer = true
        statDivider2.layer?.backgroundColor = CCMBDashPalette.divider.cgColor

        [tokenLabel, tokenValue, voucherLabel, expiryValue, statDivider1, statDivider2].forEach(addSubview)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        voucherValue.textColor = CCMBColors.series(CCMBDashPalette.codex)
        tokenLabel.textColor = CCMBDashPalette.muted
        tokenValue.textColor = CCMBDashPalette.ink
        voucherLabel.textColor = CCMBDashPalette.muted
        expiryLabel.textColor = CCMBDashPalette.muted
        expiryValue.textColor = CCMBDashPalette.muted
        statDivider1.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        statDivider2.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        super.draw(dirtyRect)
    }

    func apply(column: UsagePanelColumn, historyStrip: UsageHistoryStrip?) {
        plotView.strip = historyStrip
        let email = column.accountLines.first ?? ""
        accountLabel.stringValue = CompactDashboardView.formatAccountDisplay(email, defaultName: "본계정")

        let weeklyQuota = column.secondaryQuota ?? (column.quota?.caption == "남은 크레딧" ? nil : column.quota)
        let remainingText = weeklyQuota?.percentText ?? "—"
        let resetText = column.allRows.first(where: { $0.label.contains("주간 초기화") })?.value ?? ""
        let parsedPercent = Double(remainingText.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
        let showsBar = !((weeklyQuota?.fraction ?? 1) <= 0)
        quotaColumn.apply(
            label: "주간",
            value: remainingText,
            color: CCMBDashPalette.codex,
            reset: resetText,
            barPercent: parsedPercent,
            showsBar: showsBar
        )
        quotaBar.isHidden = true

        // Credit token balance
        if let creditRow = column.allRows.first(where: { $0.label.contains("남은 크레딧") }) {
            if creditRow.value == "무제한" {
                tokenValue.stringValue = "무제한"
            } else if let num = Double(creditRow.value.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)) {
                tokenValue.stringValue = CompactDashboardView.formatGroupedInteger(num)
            } else {
                tokenValue.stringValue = creditRow.value
            }
        } else {
            tokenValue.stringValue = "—"
        }

        // Reset vouchers
        if let voucherRow = column.allRows.first(where: { $0.label.contains("리셋권") || $0.label == "초기화" }) {
            let countStr = voucherRow.value.replacingOccurrences(of: "개", with: "").trimmingCharacters(in: .whitespaces)
            voucherValue.stringValue = countStr.isEmpty ? "—" : "\(countStr)개"

            if let detail = voucherRow.detail, !detail.isEmpty {
                // Strip "만료 " and "1개 ·" prefixes
                let lines = detail.components(separatedBy: "\n").map { line in
                    var clean = line.replacingOccurrences(of: "만료 ", with: "")
                    if clean.hasPrefix("1개 · ") { clean = String(clean.dropFirst(5)) }
                    if clean.hasPrefix("1개 ·") { clean = String(clean.dropFirst(4)) }
                    return clean.trimmingCharacters(in: .whitespaces)
                }
                expiryValue.stringValue = lines.prefix(2).joined(separator: "\n")
            } else {
                expiryValue.stringValue = "없음"
            }
        } else {
            voucherValue.stringValue = "—"
            expiryValue.stringValue = "없음"
        }
        voucherLabel.stringValue = "리셋권 \(voucherValue.stringValue)"

        if !column.statusLines.isEmpty {
            noticeLabel.stringValue = column.statusLines.joined(separator: " · ")
            noticeLabel.textColor = column.statusColor
            noticeLabel.isHidden = false
        } else {
            noticeLabel.isHidden = true
        }

        let summary = "Codex 주간 남음 \(remainingText), 토큰 \(tokenValue.stringValue), 리셋권 \(voucherValue.stringValue)"
        setAccessibilityLabel(summary)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 12
        iconView.frame = NSRect(x: pad, y: 8, width: 32, height: 32)

        let blockW: CGFloat = 236
        let blockX = w - pad - blockW
        let colW = (blockW - 2) / 3.0

        let headerTextW = max(80, blockX - (pad + 40) - 8)
        titleLabel.frame = NSRect(x: pad + 40, y: 7, width: headerTextW, height: 20)
        accountLabel.frame = NSRect(x: pad + 40, y: 27, width: headerTextW, height: 15)

        voucherLabel.frame = NSRect(x: blockX, y: 5, width: colW, height: 15)
        expiryValue.frame = NSRect(x: blockX, y: 22, width: colW, height: 32)
        statDivider1.frame = NSRect(x: blockX + colW, y: 8, width: 1, height: 48)

        quotaColumn.frame = NSRect(x: blockX + colW + 1, y: 5, width: colW, height: 70)
        statDivider2.frame = NSRect(x: blockX + colW * 2 + 1, y: 8, width: 1, height: 48)

        tokenLabel.frame = NSRect(x: blockX + colW * 2 + 2, y: 5, width: colW, height: 15)
        tokenValue.frame = NSRect(x: blockX + colW * 2 + 2, y: 22, width: colW, height: 26)

        quotaBar.frame = .zero

        layoutNoticeAndPlot()
    }
}

/// Claude Card: 139pt target height.
/// Quota row: 세션, 주간, 페이블 3 columns with fill bar for primary.
@MainActor
final class CompactClaudeCardView: CompactAccountCardBaseView {
    private let sessionColumn = CompactQuotaMetricColumnView()
    private let weekColumn = CompactQuotaMetricColumnView()
    private let fableColumn = CompactQuotaMetricColumnView()
    private let divider1 = NSView()
    private let divider2 = NSView()
    private let quotaBar = CompactQuotaFillBar()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.kind = .claude
        titleLabel.stringValue = "Claude"
        accountLabel.stringValue = "본계정"

        divider1.wantsLayer = true
        divider1.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        divider2.wantsLayer = true
        divider2.layer?.backgroundColor = CCMBDashPalette.divider.cgColor

        quotaBar.tint = CCMBDashPalette.claude
        [fableColumn, divider1, sessionColumn, divider2, weekColumn, quotaBar].forEach(addSubview)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        divider1.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        divider2.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        super.draw(dirtyRect)
    }

    func apply(column: UsagePanelColumn, historyStrip: UsageHistoryStrip?) {
        plotView.strip = historyStrip
        let email = column.accountLines.first ?? ""
        accountLabel.stringValue = CompactDashboardView.formatAccountDisplay(email, defaultName: "본계정")

        let parsePercent: (String) -> Double? = { text in
            Double(text.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
        }

        let sessionPercent = column.quota?.percentText ?? "—"
        let sessionReset = column.allRows.first(where: { $0.label.contains("세션 초기화") })?.value ?? ""
        sessionColumn.apply(
            label: "세션",
            value: sessionPercent,
            color: CCMBDashPalette.claude,
            reset: sessionReset,
            barPercent: parsePercent(sessionPercent) ?? column.quota.map { $0.fraction * 100 },
            showsBar: true
        )

        let weekQuota = column.tertiaryQuota ?? column.secondaryQuota
        let weekPercent = weekQuota?.percentText ?? "—"
        let weekReset = column.allRows.first(where: { $0.label.contains("주간 초기화") })?.value ?? ""
        weekColumn.apply(
            label: "주간",
            value: weekPercent,
            color: CCMBDashPalette.claude,
            reset: weekReset,
            barPercent: parsePercent(weekPercent) ?? weekQuota.map { $0.fraction * 100 },
            showsBar: true
        )

        let fableQuota = column.tertiaryQuota != nil ? column.secondaryQuota : nil
        let fablePercent = fableQuota?.percentText ?? "—"
        let fableReset = column.allRows.first(where: { $0.label.contains("Fable 초기화") })?.value ?? ""
        fableColumn.apply(
            label: "페이블",
            value: fablePercent,
            color: CCMBDashPalette.fable,
            reset: fableReset,
            barPercent: parsePercent(fablePercent) ?? fableQuota.map { $0.fraction * 100 },
            showsBar: true
        )

        quotaBar.isHidden = true

        if !column.statusLines.isEmpty {
            noticeLabel.stringValue = column.statusLines.joined(separator: " · ")
            noticeLabel.textColor = column.statusColor
            noticeLabel.isHidden = false
        } else {
            noticeLabel.isHidden = true
        }

        let summary = "Claude 페이블 남음 \(fablePercent), 세션 \(sessionPercent), 주간 \(weekPercent)"
        setAccessibilityLabel(summary)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 12
        iconView.frame = NSRect(x: pad, y: 8, width: 32, height: 32)

        let blockW: CGFloat = 236
        let blockX = w - pad - blockW
        let colW = (blockW - 2) / 3.0

        let headerTextW = max(80, blockX - (pad + 40) - 8)
        titleLabel.frame = NSRect(x: pad + 40, y: 7, width: headerTextW, height: 20)
        accountLabel.frame = NSRect(x: pad + 40, y: 27, width: headerTextW, height: 15)

        fableColumn.frame = NSRect(x: blockX, y: 5, width: colW, height: 70)
        divider1.frame = NSRect(x: blockX + colW, y: 8, width: 1, height: 48)

        sessionColumn.frame = NSRect(x: blockX + colW + 1, y: 5, width: colW, height: 70)
        divider2.frame = NSRect(x: blockX + colW * 2 + 1, y: 8, width: 1, height: 48)

        weekColumn.frame = NSRect(x: blockX + colW * 2 + 2, y: 5, width: colW, height: 70)

        quotaBar.frame = .zero

        layoutNoticeAndPlot()
    }
}

/// Gemini Card: 132pt target height.
/// Quota row: 세션, 주간 2 columns with fill bar for primary.
@MainActor
final class CompactGeminiCardView: CompactAccountCardBaseView {
    private let sessionColumn = CompactQuotaMetricColumnView()
    private let weekColumn = CompactQuotaMetricColumnView()
    private let divider = NSView()
    private let quotaBar = CompactQuotaFillBar()
    private let accountColor: NSColor

    init(frame frameRect: NSRect, accountTitle: String, color: NSColor) {
        self.accountColor = color
        super.init(frame: frameRect)
        iconView.kind = .gemini(color: color)
        titleLabel.stringValue = "Gemini"
        accountLabel.stringValue = accountTitle

        divider.wantsLayer = true
        divider.layer?.backgroundColor = CCMBDashPalette.divider.cgColor

        quotaBar.tint = color
        // A measured 0% is a real sample, not an absent one: keep zero
        // buckets visible instead of suppressing their markers.
        plotView.marksOnlyPositive = false
        // The stretch before the first sample is not "uncollected"; leave it
        // as ordinary empty grid.
        plotView.pastEmptyStateMessage = nil
        [sessionColumn, divider, weekColumn, quotaBar].forEach(addSubview)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        divider.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        super.draw(dirtyRect)
    }

    func apply(
        email: String?,
        sessionPercent: String,
        sessionReset: String,
        weekPercent: String,
        weekReset: String,
        statusText: String?,
        statusColor: NSColor,
        historyStrip: UsageHistoryStrip?
    ) {
        plotView.strip = historyStrip
        if let email, !email.isEmpty {
            accountLabel.stringValue = CompactDashboardView.formatAccountDisplay(email, defaultName: accountLabel.stringValue)
        }

        let parsePercent: (String) -> Double? = { text in
            Double(text.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces))
        }

        sessionColumn.apply(
            label: "세션",
            value: sessionPercent,
            color: accountColor,
            reset: sessionReset,
            barPercent: parsePercent(sessionPercent),
            showsBar: true
        )
        weekColumn.apply(
            label: "주간",
            value: weekPercent,
            color: accountColor,
            reset: weekReset,
            barPercent: parsePercent(weekPercent),
            showsBar: true
        )
        quotaBar.isHidden = true

        if let statusText, !statusText.isEmpty {
            noticeLabel.stringValue = statusText
            noticeLabel.textColor = statusColor
            noticeLabel.isHidden = false
        } else {
            noticeLabel.isHidden = true
        }

        let summary = "Gemini \(accountLabel.stringValue) 세션 남음 \(sessionPercent), 주간 \(weekPercent)"
        setAccessibilityLabel(summary)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 12
        iconView.frame = NSRect(x: pad, y: 8, width: 32, height: 32)

        let blockW: CGFloat = 236
        let blockX = w - pad - blockW
        let colW = (blockW - 2) / 3.0

        let headerTextW = max(80, blockX - (pad + 40) - 8)
        titleLabel.frame = NSRect(x: pad + 40, y: 7, width: headerTextW, height: 20)
        accountLabel.frame = NSRect(x: pad + 40, y: 27, width: headerTextW, height: 15)

        sessionColumn.frame = NSRect(x: blockX + colW + 1, y: 5, width: colW, height: 70)
        divider.frame = NSRect(x: blockX + colW * 2 + 1, y: 8, width: 1, height: 48)
        weekColumn.frame = NSRect(x: blockX + colW * 2 + 2, y: 5, width: colW, height: 70)

        quotaBar.frame = .zero

        layoutNoticeAndPlot()
    }
}

enum NASConnectionDisplayState: Equatable {
    case normal
    case grayRetry(message: String)
    case commonWarning(message: String)
    case authError(message: String)
}

@MainActor
enum CCMBNASDashboardOverlayStore {
    struct State: Equatable {
        var isNASMode: Bool = false
        var exaone: EXAONEQuotaSnapshot? = nil
        var exaoneProbe: EXAONEProbeState? = nil
        var connectionState: NASConnectionDisplayState = .normal
    }

    static var current = State()
}

/// Single common status banner for NAS mode (3m+ gray retry, 10m+ warning, or immediate auth/permission error).
@MainActor
final class CompactNASBannerView: NSView {
    private var state: NASConnectionDisplayState = .normal
    private let messageField: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 11, weight: .medium)
        field.textColor = CCMBDashPalette.muted
        field.maximumNumberOfLines = 0
        field.lineBreakMode = .byWordWrapping
        field.usesSingleLineMode = false
        return field
    }()

    private var rawColor: NSColor = CCMBDashPalette.ink

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
        addSubview(messageField)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(_ newState: NASConnectionDisplayState) {
        state = newState
        switch newState {
        case .normal:
            isHidden = true
            messageField.stringValue = ""
            setAccessibilityLabel("")
        case .grayRetry(let message), .commonWarning(let message), .authError(let message):
            isHidden = false
            messageField.stringValue = message
            messageField.textColor = currentTextColor()
            setAccessibilityLabel(message)
        }
        needsLayout = true
        needsDisplay = true
    }

    func requiredHeight(forWidth width: CGFloat) -> CGFloat {
        guard !isHidden else { return 0 }
        let textWidth = max(40, width - 24)
        let measured = messageField.sizeThatFits(NSSize(width: textWidth, height: 240)).height
        return max(28, ceil(measured) + 12)
    }

    private func currentTextColor() -> NSColor {
        switch state {
        case .normal, .grayRetry:
            return CCMBDashPalette.muted
        case .commonWarning:
            return CCMBColors.warn
        case .authError:
            return CCMBColors.danger
        }
    }

    private func currentBorderColor() -> NSColor {
        switch state {
        case .normal, .grayRetry:
            return BKStyleTokens.cardRim
        case .commonWarning:
            return CCMBColors.warn.withAlphaComponent(0.55)
        case .authError:
            return CCMBColors.danger.withAlphaComponent(0.55)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        messageField.textColor = currentTextColor()
        super.draw(dirtyRect)
        guard !isHidden, bounds.width > 0, bounds.height > 0 else { return }
        let cardPath = NSBezierPath(roundedRect: bounds, xRadius: CCMBDashPalette.cardRadius, yRadius: CCMBDashPalette.cardRadius)
        CCMBDashPalette.cardBackground.setFill()
        cardPath.fill()
        currentBorderColor().setStroke()
        cardPath.lineWidth = 1
        cardPath.stroke()
    }

    override func layout() {
        super.layout()
        let padX: CGFloat = 12
        let padY: CGFloat = 6
        messageField.frame = NSRect(
            x: padX,
            y: padY,
            width: max(0, bounds.width - padX * 2),
            height: max(0, bounds.height - padY * 2)
        )
    }
}

/// EXAONE Card: 148pt target height (matching Gemini card).
/// Quota row: 일일 %, 남은 요청 count with fill bar, 24h plot.
@MainActor
final class CompactExaoneCardView: CompactAccountCardBaseView {
    private let dailyColumn = CompactQuotaMetricColumnView()
    private let remainingColumn = CompactQuotaMetricColumnView()
    private let divider = NSView()
    private let quotaBar = CompactQuotaFillBar()
    private var currentIsExpired = false
    /// "이후 N건 기록 …" on its own wrapped lines under the observation time,
    /// so the 440pt card shows it in full instead of truncating one line.
    private let sinceLabel: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = .systemFont(ofSize: 10)
        field.textColor = CCMBDashPalette.muted
        field.maximumNumberOfLines = 3
        field.lineBreakMode = .byWordWrapping
        field.isHidden = true
        return field
    }()

    private static let todayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let otherDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "M/d HH:mm"
        return formatter
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.kind = .exaone
        titleLabel.stringValue = "EXAONE"
        accountLabel.stringValue = "미수집"

        divider.wantsLayer = true
        divider.layer?.backgroundColor = CCMBDashPalette.divider.cgColor

        quotaBar.tint = CCMBDashPalette.exaone
        plotView.marksOnlyPositive = true
        plotView.emptyStateMessage = "다음 기록부터 사용량이 표시됩니다"
        // A missing first sample is not evidence that the gap was uncollected;
        // keep the pre-sample area as ordinary empty grid.
        plotView.pastEmptyStateMessage = nil
        plotView.centersPastEmptyStateMessage = false
        [dailyColumn, divider, remainingColumn, quotaBar, sinceLabel].forEach(addSubview)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        divider.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        if currentIsExpired {
            noticeLabel.textColor = CCMBColors.warn
        }
        super.draw(dirtyRect)
    }

    private static func formatTimestamp(_ date: Date, relativeTo now: Date) -> String {
        if Calendar.autoupdatingCurrent.isDate(date, inSameDayAs: now) {
            return todayFormatter.string(from: date)
        }
        return otherDayFormatter.string(from: date)
    }

    /// Separate from the observed quota: never subtracted, boundary/incomplete never summed.
    static func sinceObservedText(_ since: EXAONESinceObserved?) -> String? {
        guard let since else { return nil }
        var text = "이후 \(since.requests)건 기록"
        if since.boundaryRequests > 0 { text += " · 경계구간 \(since.boundaryRequests)건 별도" }
        if !since.windowComplete { text += " · 기록 불완전" }
        return text
    }

    func apply(snapshot: EXAONEQuotaSnapshot?, now: Date = Date()) {
        let samples = ExaoneHistory.samples(recording: snapshot, now: now)
        plotView.emptyStateMessage = snapshot == nil
            ? "EXAONE 실제 조회 정보가 없습니다"
            : "다음 기록부터 사용량이 표시됩니다"
        plotView.strip = UsageHistoryStrip(
            caption: "EXAONE",
            series: [UsageHistorySeries(label: "EXAONE", samples: samples, color: CCMBDashPalette.exaone)],
            slotCount: 48,
            unitSuffix: "회",
            accessibilityValue: "EXAONE 24시간 사용 기록"
        )

        guard let snapshot else {
            currentIsExpired = false
            accountLabel.stringValue = "미수집"
            sinceLabel.stringValue = ""
            sinceLabel.isHidden = true
            dailyColumn.apply(label: "일일", value: "—", color: CCMBDashPalette.muted, reset: "", barPercent: nil, showsBar: true)
            remainingColumn.apply(label: "남은 요청", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            quotaBar.isHidden = true
            noticeLabel.isHidden = true
            setAccessibilityLabel("EXAONE 요청 미수집")
            needsLayout = true
            needsDisplay = true
            return
        }

        let expired = snapshot.isExpired(at: now)
        let stale = snapshot.isStale(at: now)
        let previousDay = snapshot.isPreviousDay(at: now)
        let probeState = CCMBNASDashboardOverlayStore.current.exaoneProbe
        let probeFailed = probeState == .failed
        let isUnavailable = expired || stale || previousDay || probeFailed
        currentIsExpired = isUnavailable
        let obsText = Self.formatTimestamp(snapshot.observedAt, relativeTo: now)
        let sinceText = Self.sinceObservedText(snapshot.sinceObserved)
        accountLabel.stringValue = "\(obsText) 확인"
        sinceLabel.stringValue = sinceText ?? ""
        sinceLabel.isHidden = sinceText == nil
        toolTip = sinceText.map { "\(obsText) 확인 · \($0)" }

        let percent: Double? = (!isUnavailable && snapshot.total > 0)
            ? min(max(Double(snapshot.left) / Double(snapshot.total) * 100.0, 0), 100)
            : nil
        let percentText = isUnavailable ? "—" : (snapshot.remainingPercentInt().map { "\($0)%" } ?? "—")
        let leftText = isUnavailable ? "—" : CompactDashboardView.formatGroupedInteger(Double(snapshot.left))
        let totalText = CompactDashboardView.formatGroupedInteger(Double(snapshot.total))
        let valueColor = isUnavailable ? CCMBDashPalette.muted : CCMBDashPalette.exaone

        dailyColumn.apply(
            label: "일일",
            value: percentText,
            color: valueColor,
            reset: isUnavailable ? "" : "내일 00:00",
            barPercent: percent,
            showsBar: true
        )
        remainingColumn.apply(
            label: "남은 요청",
            value: leftText,
            color: valueColor,
            reset: isUnavailable ? "" : "/ \(totalText)회",
            showsBar: false
        )

        quotaBar.isHidden = true

        if probeFailed {
            noticeLabel.stringValue = "조회 실패"
            noticeLabel.textColor = CCMBColors.danger
            noticeLabel.isHidden = false
        } else if expired || previousDay {
            if let validUntil = snapshot.validUntil {
                noticeLabel.stringValue = "만료됨 · \(Self.formatTimestamp(validUntil, relativeTo: now))"
            } else {
                noticeLabel.stringValue = "만료됨"
            }
            noticeLabel.textColor = CCMBColors.warn
            noticeLabel.isHidden = false
        } else if stale {
            noticeLabel.stringValue = "오래된 정보 (600초 초과)"
            noticeLabel.textColor = CCMBColors.warn
            noticeLabel.isHidden = false
        } else if probeState == .running || probeState == .busy {
            noticeLabel.stringValue = "갱신 중…"
            noticeLabel.textColor = CCMBDashPalette.muted
            noticeLabel.isHidden = false
        } else {
            noticeLabel.isHidden = true
        }

        if probeFailed {
            setAccessibilityLabel("EXAONE 일일 남음 —, 남은 요청 —, \(obsText) 확인, 조회 실패")
        } else if expired || previousDay {
            setAccessibilityLabel("EXAONE 일일 남음 —, 남은 요청 —, \(obsText) 확인, 만료됨")
        } else if stale {
            setAccessibilityLabel("EXAONE 일일 남음 —, 남은 요청 —, \(obsText) 확인, 오래됨")
        } else {
            setAccessibilityLabel("EXAONE 일일 남음 \(percentText), 남은 요청 \(leftText) / \(totalText)회, \(obsText) 확인")
        }
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 12
        iconView.frame = NSRect(x: pad, y: 8, width: 32, height: 32)

        let blockW: CGFloat = 236
        let blockX = w - pad - blockW
        let colW = (blockW - 2) / 3.0

        let headerTextW = max(80, blockX - (pad + 40) - 8)
        titleLabel.frame = NSRect(x: pad + 40, y: 7, width: headerTextW, height: 20)
        accountLabel.frame = NSRect(x: pad + 40, y: 27, width: headerTextW, height: 15)
        sinceLabel.frame = NSRect(x: pad + 40, y: 43, width: headerTextW, height: 32)

        dailyColumn.frame = NSRect(x: blockX + colW + 1, y: 5, width: colW, height: 70)
        divider.frame = NSRect(x: blockX + colW * 2 + 1, y: 8, width: 1, height: 48)
        remainingColumn.frame = NSRect(x: blockX + colW * 2 + 2, y: 5, width: colW, height: 70)

        quotaBar.frame = .zero

        layoutNoticeAndPlot()
    }
}

/// Max Relay Card: 130pt / 144pt target height (matching Codex/Claude/EXAONE cards).
/// Displays connection status, 진행 중, 오늘 처리, 오늘 성공률, and 24h processed count yellow chart.
@MainActor
final class CompactMaxRelayCardView: CompactAccountCardBaseView {
    private let runningColumn = CompactQuotaMetricColumnView()
    private let todayColumn = CompactQuotaMetricColumnView()
    private let successRateColumn = CompactQuotaMetricColumnView()
    private let divider1 = NSView()
    private let divider2 = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.kind = .maxRelay
        titleLabel.stringValue = "Max Relay"
        accountLabel.stringValue = "확인 중…"

        divider1.wantsLayer = true
        divider1.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        divider2.wantsLayer = true
        divider2.layer?.backgroundColor = CCMBDashPalette.divider.cgColor

        plotView.marksOnlyPositive = true
        plotView.pastEmptyStateMessage = nil
        plotView.centersPastEmptyStateMessage = false
        plotView.emptyStateMessage = "Max Relay 상태를 확인 중입니다"

        [runningColumn, divider1, todayColumn, divider2, successRateColumn].forEach(addSubview)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        divider1.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        divider2.layer?.backgroundColor = CCMBDashPalette.divider.cgColor
        super.draw(dirtyRect)
    }

    func apply(state: MaxRelayDisplayState, now: Date = Date()) {
        accountLabel.stringValue = state.statusTitle

        switch state {
        case .idle, .loading:
            runningColumn.apply(label: "진행 중", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            todayColumn.apply(label: "오늘 처리", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            successRateColumn.apply(label: "오늘 성공률", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            noticeLabel.isHidden = true
            plotView.emptyStateMessage = "Max Relay 상태를 확인 중입니다"
            plotView.strip = UsageHistoryStrip(
                caption: "Max Relay",
                series: [UsageHistorySeries(label: "Max Relay", samples: [], color: CCMBDashPalette.maxRelay)],
                slotCount: 48,
                unitSuffix: "건",
                accessibilityValue: "Max Relay 24시간 처리 건수"
            )
            setAccessibilityLabel("Max Relay 확인 중")

        case .unconfigured:
            runningColumn.apply(label: "진행 중", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            todayColumn.apply(label: "오늘 처리", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            successRateColumn.apply(label: "오늘 성공률", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            noticeLabel.stringValue = "Max Relay 설정이 없습니다"
            noticeLabel.textColor = CCMBDashPalette.muted
            noticeLabel.isHidden = false
            // The notice row already says this; don't repeat it in the chart.
            plotView.emptyStateMessage = ""
            plotView.strip = UsageHistoryStrip(
                caption: "Max Relay",
                series: [UsageHistorySeries(label: "Max Relay", samples: [], color: CCMBDashPalette.maxRelay)],
                slotCount: 48,
                unitSuffix: "건",
                accessibilityValue: "Max Relay 설정 없음"
            )
            setAccessibilityLabel("Max Relay 설정 없음")

        case .invalidConfig(let reason), .disconnected(let reason):
            runningColumn.apply(label: "진행 중", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            todayColumn.apply(label: "오늘 처리", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            successRateColumn.apply(label: "오늘 성공률", value: "—", color: CCMBDashPalette.muted, reset: "", showsBar: false)
            noticeLabel.stringValue = reason
            noticeLabel.textColor = CCMBColors.warn
            noticeLabel.isHidden = false
            plotView.emptyStateMessage = ""
            plotView.strip = UsageHistoryStrip(
                caption: "Max Relay",
                series: [UsageHistorySeries(label: "Max Relay", samples: [], color: CCMBDashPalette.maxRelay)],
                slotCount: 48,
                unitSuffix: "건",
                accessibilityValue: "Max Relay \(state.statusTitle)"
            )
            setAccessibilityLabel("Max Relay \(state.statusTitle), \(reason)")

        case .connected(let snapshot, _):
            let runningText = "\(CompactDashboardView.formatGroupedInteger(Double(snapshot.running)))건"
            let todayText = "\(CompactDashboardView.formatGroupedInteger(Double(snapshot.today)))건"
            let rateText = snapshot.successRatePercent.map { "\($0)%" } ?? "—"
            let rateColor = snapshot.successRatePercent == nil ? CCMBDashPalette.muted : CCMBDashPalette.maxRelay

            runningColumn.apply(label: "진행 중", value: runningText, color: CCMBDashPalette.maxRelay, reset: "", showsBar: false)
            todayColumn.apply(label: "오늘 처리", value: todayText, color: CCMBDashPalette.maxRelay, reset: "", showsBar: false)
            successRateColumn.apply(label: "오늘 성공률", value: rateText, color: rateColor, reset: "", showsBar: false)
            noticeLabel.isHidden = true

            let samples = MaxRelayHistory.samples(from: snapshot, now: now)
            plotView.emptyStateMessage = "집계된 24시간 처리 기록이 없습니다"
            plotView.strip = UsageHistoryStrip(
                caption: "Max Relay",
                series: [UsageHistorySeries(label: "Max Relay", samples: samples, color: CCMBDashPalette.maxRelay)],
                slotCount: 48,
                unitSuffix: "건",
                accessibilityValue: "Max Relay 24시간 처리 건수"
            )
            setAccessibilityLabel("Max Relay 정상 연결, 진행 중 \(runningText), 오늘 처리 \(todayText), 오늘 성공률 \(rateText)")
        }

        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let pad: CGFloat = 12
        iconView.frame = NSRect(x: pad, y: 8, width: 32, height: 32)

        let blockW: CGFloat = 236
        let blockX = w - pad - blockW
        let colW = (blockW - 2) / 3.0

        let headerTextW = max(80, blockX - (pad + 40) - 8)
        titleLabel.frame = NSRect(x: pad + 40, y: 7, width: headerTextW, height: 20)
        accountLabel.frame = NSRect(x: pad + 40, y: 27, width: headerTextW, height: 15)

        runningColumn.frame = NSRect(x: blockX, y: 5, width: colW, height: 70)
        divider1.frame = NSRect(x: blockX + colW, y: 8, width: 1, height: 48)

        todayColumn.frame = NSRect(x: blockX + colW + 1, y: 5, width: colW, height: 70)
        divider2.frame = NSRect(x: blockX + colW * 2 + 1, y: 8, width: 1, height: 48)

        successRateColumn.frame = NSRect(x: blockX + colW * 2 + 2, y: 5, width: colW, height: 70)

        layoutNoticeAndPlot()
    }
}

/// The entire narrow 440pt pale ice blue dashboard view containing stacked white cards.
@MainActor
final class CompactDashboardView: NSView {
    static let viewWidth: CGFloat = 440.0
    static let cardGap: CGFloat = 6.0
    static let sidePadding: CGFloat = 10.0
    /// Two 420pt cards, one gap and both side paddings.
    static let twoColumnViewWidth: CGFloat = viewWidth * 2 - sidePadding * 2 + cardGap

    static func width(columns: Int) -> CGFloat {
        columns == 2 ? twoColumnViewWidth : viewWidth
    }

    /// 1 (stacked) or 2 (grid of equal-sized cards).
    var columnCount = 1 {
        didSet { if columnCount != oldValue { layoutCards() } }
    }

    let nasBannerView = CompactNASBannerView()
    let codexCard = CompactCodexCardView()
    let claudeCard = CompactClaudeCardView()
    let geminiMainCard = CompactGeminiCardView(frame: .zero, accountTitle: "본계정", color: CCMBDashPalette.geminiMain)
    let geminiSecondCard = CompactGeminiCardView(frame: .zero, accountTitle: "부계정", color: CCMBDashPalette.geminiSecond)
    let exaoneCard = CompactExaoneCardView()
    let maxRelayCard = CompactMaxRelayCardView()
    var nasOverlayOverride: CCMBNASDashboardOverlayStore.State?

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { frame.size }

    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.viewWidth, height: 976))
        [nasBannerView, codexCard, claudeCard, geminiMainCard, geminiSecondCard, exaoneCard, maxRelayCard].forEach(addSubview)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let gradient = NSGradient(starting: CCMBDashPalette.canvasTop, ending: CCMBDashPalette.canvasBottom)
        gradient?.draw(in: bounds, angle: 90.0)
    }

    static func formatAccountDisplay(_ raw: String, defaultName: String) -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || clean == "계정 정보 없음" { return defaultName }
        var email = clean
        for prefix in ["본계정 ", "부계정 ", "세 번째 계정 ", "세 번째 ", "계정 "] {
            if email.hasPrefix(prefix) {
                email = String(email.dropFirst(prefix.count))
                break
            }
        }
        if let atIndex = email.firstIndex(of: "@") {
            let local = String(email[email.startIndex..<atIndex])
            return local.isEmpty ? defaultName : local
        }
        return email.isEmpty ? defaultName : email
    }

    static func formatGroupedInteger(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.roundingMode = .down
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.0f", value.rounded(.towardZero))
    }

    func apply(
        model: UsagePanelModel,
        codexHistory: UsageHistoryStrip?,
        claudeHistory: UsageHistoryStrip?,
        geminiHistory: UsageHistoryStrip?
    ) {
        let overlay = nasOverlayOverride ?? CCMBNASDashboardOverlayStore.current
        if overlay.isNASMode {
            nasBannerView.apply(overlay.connectionState)
        } else {
            nasBannerView.apply(.normal)
        }
        exaoneCard.isHidden = false
        exaoneCard.apply(snapshot: overlay.exaone)
        maxRelayCard.isHidden = false
        maxRelayCard.apply(state: MaxRelayStore.shared.state)

        // 1. Codex Card
        codexCard.apply(column: model.codex, historyStrip: codexHistory)

        // 2. Claude Card
        claudeCard.apply(column: model.claude, historyStrip: claudeHistory)

        // 3. Extract individual Gemini account strips if available
        let (geminiMainStrip, geminiSecondStrip) = splitGeminiStrip(geminiHistory)

        // Gemini columns helper
        let geminiCol = model.gemini
        func resetValue(_ keys: [String]) -> String {
            geminiCol.allRows.first(where: { row in keys.contains(where: { row.label.contains($0) }) })?.value ?? ""
        }

        let mainEmail = geminiCol.accountLines.first(where: { $0.contains("본") }) ?? geminiCol.accountLines.first
        geminiMainCard.apply(
            email: mainEmail,
            sessionPercent: geminiCol.quota?.percentText ?? "—",
            sessionReset: resetValue(["본 세션", "C세션 초기화"]),
            weekPercent: geminiCol.secondaryQuota?.percentText ?? "—",
            weekReset: resetValue(["본 주간", "C주간 초기화"]),
            statusText: geminiCol.statusLines.first(where: { $0.contains("본계정") }),
            statusColor: geminiCol.statusColor,
            historyStrip: geminiMainStrip
        )

        let secondEmail = geminiCol.accountLines.first(where: { $0.contains("부") }) ?? (geminiCol.accountLines.count > 1 ? geminiCol.accountLines[1] : nil)
        geminiSecondCard.apply(
            email: secondEmail,
            sessionPercent: geminiCol.tertiaryQuota?.percentText ?? "—",
            sessionReset: resetValue(["부 세션", "O세션 초기화"]),
            weekPercent: geminiCol.quaternaryQuota?.percentText ?? "—",
            weekReset: resetValue(["부 주간", "O주간 초기화"]),
            statusText: geminiCol.statusLines.first(where: { $0.contains("부계정") }),
            statusColor: geminiCol.statusColor,
            historyStrip: geminiSecondStrip
        )

        layoutCards()
    }

    func applyMaxRelay(_ state: MaxRelayDisplayState) {
        maxRelayCard.isHidden = false
        maxRelayCard.apply(state: state)
        layoutCards()
    }

    private func splitGeminiStrip(_ full: UsageHistoryStrip?) -> (main: UsageHistoryStrip?, second: UsageHistoryStrip?) {
        guard let full else { return (nil, nil) }
        guard full.series.count > 1 else {
            return (full, nil)
        }
        func singleSeriesStrip(from series: UsageHistorySeries) -> UsageHistoryStrip {
            UsageHistoryStrip(
                caption: "\(series.label) \(series.samples.last.map { UsageConsumptionCore.amountTitle($0.amount, unit: full.unitSuffix) } ?? "—")",
                series: [series],
                slotCount: full.slotCount,
                unitSuffix: full.unitSuffix,
                accessibilityValue: "\(series.label) 24시간 사용 기록",
                sourceNote: full.sourceNote
            )
        }
        var main: UsageHistoryStrip? = nil
        var second: UsageHistoryStrip? = nil

        for s in full.series {
            if s.label.contains("본") || s.color == CCMBDashPalette.geminiMain {
                main = singleSeriesStrip(from: s)
            } else if s.label.contains("부") || s.color == CCMBDashPalette.geminiSecond {
                second = singleSeriesStrip(from: s)
            }
        }
        if main == nil, !full.series.isEmpty { main = singleSeriesStrip(from: full.series[0]) }
        if second == nil, full.series.count > 1 { second = singleSeriesStrip(from: full.series[1]) }
        return (main, second)
    }

    /// Cards in reading order; with two columns each consecutive pair is a row.
    private var visibleCards: [CompactAccountCardBaseView] {
        let cards: [CompactAccountCardBaseView] = [
            codexCard, claudeCard, geminiMainCard, geminiSecondCard, exaoneCard, maxRelayCard
        ]
        return cards.filter { !$0.isHidden }
    }

    private func cardHeight(_ card: CompactAccountCardBaseView, columns: Int) -> CGFloat {
        130 + (columns == 2 ? gridNoticeHeight : card.noticeHeight)
    }

    private var gridNoticeHeight: CGFloat {
        visibleCards.map { $0.noticeHeight }.max() ?? 0
    }

    private func cardRows(columns: Int) -> [[CompactAccountCardBaseView]] {
        let cards = visibleCards
        return stride(from: 0, to: cards.count, by: columns).map {
            Array(cards[$0..<min($0 + columns, cards.count)])
        }
    }

    private func bannerHeight(columns: Int) -> CGFloat {
        nasBannerView.isHidden
            ? 0
            : nasBannerView.requiredHeight(forWidth: Self.width(columns: columns) - Self.sidePadding * 2)
    }

    /// Height the current content takes with the given column count, without
    /// moving any view.
    func naturalHeight(columns: Int) -> CGFloat {
        let rows = cardRows(columns: columns)
        let banner = bannerHeight(columns: columns)
        let rowsHeight = rows.reduce(CGFloat(0)) { $0 + ($1.map { cardHeight($0, columns: columns) }.max() ?? 0) }
        return 6 + (banner > 0 ? banner + Self.cardGap : 0)
            + rowsHeight + Self.cardGap * CGFloat(max(0, rows.count - 1)) + 6
    }

    private func layoutCards() {
        let width = Self.width(columns: columnCount)
        let cardW = Self.viewWidth - Self.sidePadding * 2
        var y: CGFloat = 6

        let bannerH = bannerHeight(columns: columnCount)
        if bannerH > 0 {
            nasBannerView.frame = NSRect(x: Self.sidePadding, y: y, width: width - Self.sidePadding * 2, height: bannerH)
            y += bannerH + Self.cardGap
        }

        let reserved = columnCount == 2 ? gridNoticeHeight : 0
        visibleCards.forEach { $0.reservedNoticeHeight = reserved }

        for (rowIndex, row) in cardRows(columns: columnCount).enumerated() {
            if rowIndex > 0 { y += Self.cardGap }
            for (column, card) in row.enumerated() {
                let x = Self.sidePadding + CGFloat(column) * (cardW + Self.cardGap)
                card.frame = NSRect(x: x, y: y, width: cardW, height: cardHeight(card, columns: columnCount))
                card.needsLayout = true
            }
            y += row.map { cardHeight($0, columns: columnCount) }.max() ?? 0
        }

        y += 6

        frame = NSRect(origin: frame.origin, size: NSSize(width: width, height: y))
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }
}
