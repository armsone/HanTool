import AppKit
import CoreGraphics

/// Renders the approved 2172x724 ToolbarArtwork.png sprites into tightly-cropped,
/// transparent-background 18pt NSImages with single-pass RGBA buffer masking.
public enum ToolbarArtwork {
    public enum Kind: Hashable {
        case camera
        case translate
        case download(hasVideo: Bool)
        case chevron
        case gear
    }

    private struct PixelRect {
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
    }

    private struct CachedMask {
        let width: Int
        let height: Int
        /// Premultiplied RGBA bytes (4 bytes per pixel, top-down).
        let rgba: [UInt8]
        /// Optional secondary mask (e.g., camera sky-blue dot) that keeps its original color when body is tinted.
        let accentMask: [Bool]?
    }

    private struct ImageCacheKey: Hashable {
        let kind: Kind
        let heightTenths: Int
        let hasTint: Bool
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private static let lock = NSLock()
    private static var maskCache: [Kind: CachedMask] = [:]
    private static var imageCache: [ImageCacheKey: NSImage] = [:]
    private static var didAttemptLoad = false
    private static var sourceRGBA: [UInt8]?
    private static var sourceWidth = 0
    private static var sourceHeight = 0

    /// Renders the requested toolbar artwork at the given point height (default 18pt).
    /// - Parameters:
    ///   - kind: Which icon to extract from `ToolbarArtwork.png`.
    ///   - height: Target point height (default `18`).
    ///   - tint: Optional tint color applied to the icon body (camera's sky-blue dot is preserved).
    /// - Returns: A high-resolution `NSImage` sized to `height` pt, or an SF Symbol fallback if the PNG resource is missing.
    public static func image(for kind: Kind, height: CGFloat = 18, tint: NSColor? = nil) -> NSImage {
        let resolvedTint = tint?.usingColorSpace(.sRGB)
        let key = ImageCacheKey(
            kind: kind,
            heightTenths: Int((height * 10.0).rounded()),
            hasTint: resolvedTint != nil,
            r: UInt8(clamping: Int(((resolvedTint?.redComponent ?? 0) * 255.0).rounded())),
            g: UInt8(clamping: Int(((resolvedTint?.greenComponent ?? 0) * 255.0).rounded())),
            b: UInt8(clamping: Int(((resolvedTint?.blueComponent ?? 0) * 255.0).rounded())),
            a: UInt8(clamping: Int(((resolvedTint?.alphaComponent ?? 0) * 255.0).rounded()))
        )

        lock.lock()
        let cached = imageCache[key]
        lock.unlock()
        if let cached {
            return cached
        }

        let result: NSImage
        if let mask = cachedMask(for: kind) {
            result = makeImage(from: mask, height: height, tint: resolvedTint)
        } else {
            result = fallbackSymbol(for: kind, height: height, tint: resolvedTint)
        }

        lock.lock()
        imageCache[key] = result
        lock.unlock()
        return result
    }

    /// Inspects an `NSImage` (such as `manager.toolbarIcon()`) to determine whether it is predominantly red or blue.
    /// Returns `.systemRed` when red dominates, `.systemBlue` when blue dominates, or `nil` if indeterminate.
    public static func dominantRedOrBlue(in image: NSImage?) -> NSColor? {
        guard let image,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let w = min(cgImage.width, 64)
        let h = min(cgImage.height, 64)
        guard w > 0, h > 0 else { return nil }

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        var redScore = 0
        var blueScore = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let a = Int(rgba[i + 3])
            guard a > 40 else { continue }
            let r = Int(rgba[i])
            let b = Int(rgba[i + 2])
            if r - b > 40 {
                redScore += (r - b)
            } else if b - r > 40 {
                blueScore += (b - r)
            }
        }
        if redScore == 0 && blueScore == 0 { return nil }
        return redScore >= blueScore ? .systemRed : .systemBlue
    }

    // MARK: - Private

    private static func loadSourceIfNeeded() {
        guard !didAttemptLoad else { return }
        didAttemptLoad = true

        guard let url = Bundle.main.url(forResource: "ToolbarArtwork", withExtension: "png"),
              let nsImage = NSImage(contentsOf: url),
              let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return
        }

        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return }

        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &buffer,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        sourceRGBA = buffer
        sourceWidth = w
        sourceHeight = h
    }

    private static func cachedMask(for kind: Kind) -> CachedMask? {
        lock.lock()
        defer { lock.unlock() }

        if let existing = maskCache[kind] {
            return existing
        }
        loadSourceIfNeeded()
        guard let src = sourceRGBA, sourceWidth > 0, sourceHeight > 0 else {
            return nil
        }

        let built = buildMask(for: kind, src: src, srcW: sourceWidth, srcH: sourceHeight)
        if let built {
            maskCache[kind] = built
        }
        return built
    }

    private static func buildMask(for kind: Kind, src: [UInt8], srcW: Int, srcH: Int) -> CachedMask? {
        let region: PixelRect
        switch kind {
        case .camera:
            region = PixelRect(minX: 199, maxX: 536, minY: 212, maxY: 497)
        case .translate:
            region = PixelRect(minX: 697, maxX: 1003, minY: 214, maxY: 495)
        case .download:
            region = PixelRect(minX: 1166, maxX: 1401, minY: 213, maxY: 492)
        case .chevron:
            region = PixelRect(minX: 1428, maxX: 1540, minY: 313, maxY: 378)
        case .gear:
            region = PixelRect(minX: 1693, maxX: 1985, minY: 217, maxY: 495)
        }

        let x0 = max(0, region.minX)
        let x1 = min(srcW - 1, region.maxX)
        let y0 = max(0, region.minY)
        let y1 = min(srcH - 1, region.maxY)
        guard x0 <= x1, y0 <= y1 else { return nil }

        let regW = x1 - x0 + 1
        let regH = y1 - y0 + 1
        var tempRGBA = [UInt8](repeating: 0, count: regW * regH * 4)
        var tempAccent = [Bool](repeating: false, count: regW * regH)
        var hasAccent = false

        var tightMinX = regW
        var tightMaxX = -1
        var tightMinY = regH
        var tightMaxY = -1

        for ry in 0..<regH {
            let sy = y0 + ry
            // Exclude horizontal dotted guide lines at y = 213, 497
            if sy == 213 || sy == 497 { continue }

            for rx in 0..<regW {
                let sx = x0 + rx
                let srcIdx = (sy * srcW + sx) * 4
                let r = Int(src[srcIdx])
                let g = Int(src[srcIdx + 1])
                let b = Int(src[srcIdx + 2])
                let a = Int(src[srcIdx + 3])
                guard a > 0 else { continue }

                var keep = false
                var isAccent = false

                switch kind {
                case .camera:
                    let inDot = (457...487).contains(sx) && (299...328).contains(sy)
                    if inDot && (g - r) >= 140 {
                        keep = true
                        isAccent = true
                        hasAccent = true
                    } else if min(r, min(g, b)) >= 180 {
                        keep = true
                    }
                case .translate:
                    if (r - b) >= 140 {
                        keep = true
                    }
                case .download(let hasVideo):
                    let inDot = (1332...1399).contains(sx) && (213...277).contains(sy)
                    if inDot && !hasVideo {
                        keep = false
                    } else if (g - r) >= 140 {
                        keep = true
                    }
                case .chevron:
                    if min(r, min(g, b)) >= 130 {
                        keep = true
                    }
                case .gear:
                    if min(r, min(g, b)) >= 180 {
                        keep = true
                    }
                }

                if keep {
                    let dstIdx = (ry * regW + rx) * 4
                    tempRGBA[dstIdx] = UInt8(r)
                    tempRGBA[dstIdx + 1] = UInt8(g)
                    tempRGBA[dstIdx + 2] = UInt8(b)
                    tempRGBA[dstIdx + 3] = UInt8(a)
                    if isAccent {
                        tempAccent[ry * regW + rx] = true
                    }
                    if rx < tightMinX { tightMinX = rx }
                    if rx > tightMaxX { tightMaxX = rx }
                    if ry < tightMinY { tightMinY = ry }
                    if ry > tightMaxY { tightMaxY = ry }
                }
            }
        }

        guard tightMaxX >= tightMinX, tightMaxY >= tightMinY else { return nil }

        let cropW = tightMaxX - tightMinX + 1
        let cropH = tightMaxY - tightMinY + 1
        var cropped = [UInt8](repeating: 0, count: cropW * cropH * 4)
        var croppedAccent = hasAccent ? [Bool](repeating: false, count: cropW * cropH) : nil

        for cy in 0..<cropH {
            let ry = tightMinY + cy
            let srcRowStart = (ry * regW + tightMinX) * 4
            let dstRowStart = (cy * cropW) * 4
            cropped.replaceSubrange(
                dstRowStart..<(dstRowStart + cropW * 4),
                with: tempRGBA[srcRowStart..<(srcRowStart + cropW * 4)]
            )
            if hasAccent {
                for cx in 0..<cropW {
                    croppedAccent?[cy * cropW + cx] = tempAccent[ry * regW + (tightMinX + cx)]
                }
            }
        }

        return CachedMask(width: cropW, height: cropH, rgba: cropped, accentMask: croppedAccent)
    }

    private static func makeImage(from mask: CachedMask, height: CGFloat, tint: NSColor?) -> NSImage {
        var bytes = mask.rgba
        if let tint, let srgb = tint.usingColorSpace(.sRGB) {
            let tr = srgb.redComponent
            let tg = srgb.greenComponent
            let tb = srgb.blueComponent
            let ta = srgb.alphaComponent
            let accent = mask.accentMask

            for i in 0..<(mask.width * mask.height) {
                if let accent, accent[i] { continue }
                let idx = i * 4
                let a = CGFloat(bytes[idx + 3]) / 255.0
                guard a > 0 else { continue }
                let outA = a * ta
                bytes[idx] = UInt8(clamping: Int((tr * outA * 255.0).rounded()))
                bytes[idx + 1] = UInt8(clamping: Int((tg * outA * 255.0).rounded()))
                bytes[idx + 2] = UInt8(clamping: Int((tb * outA * 255.0).rounded()))
                bytes[idx + 3] = UInt8(clamping: Int((outA * 255.0).rounded()))
            }
        }

        let data = Data(bytes)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                width: mask.width,
                height: mask.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: mask.width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return NSImage()
        }

        let aspect = CGFloat(mask.width) / CGFloat(max(1, mask.height))
        let targetSize = NSSize(width: height * aspect, height: height)
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = targetSize
        let image = NSImage(size: targetSize)
        image.addRepresentation(rep)
        return image
    }

    /// Draws an 18pt-height non-template NSImage for the interaction-unlock toolbar button
    /// so SwiftUI `Menu` renders it at the exact same visual height as `camera` (18pt).
    public static func interactionUnlockImage(
        mode: InteractionUnlockMode,
        height: CGFloat = 18,
        tint: NSColor
    ) -> NSImage {
        let size = NSSize(width: height, height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            let scale = height / 18.0
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.scaleBy(x: scale, y: scale)
            }
            defer {
                NSGraphicsContext.current?.cgContext.restoreGState()
            }

            tint.setStroke()
            tint.setFill()

            switch mode {
            case .auto:
                let circle = NSBezierPath(ovalIn: NSRect(x: 1.5, y: 1.5, width: 15.0, height: 15.0))
                circle.lineWidth = 1.6
                circle.stroke()

                let pointer = NSBezierPath()
                pointer.move(to: NSPoint(x: 6.4, y: 13.0))
                pointer.line(to: NSPoint(x: 6.4, y: 5.4))
                pointer.line(to: NSPoint(x: 8.6, y: 7.3))
                pointer.line(to: NSPoint(x: 10.2, y: 4.6))
                pointer.line(to: NSPoint(x: 11.6, y: 5.3))
                pointer.line(to: NSPoint(x: 10.0, y: 8.0))
                pointer.line(to: NSPoint(x: 12.7, y: 8.3))
                pointer.close()
                pointer.fill()

            case .force:
                let body = NSBezierPath(roundedRect: NSRect(x: 3.5, y: 2.0, width: 11.0, height: 8.5), xRadius: 2.0, yRadius: 2.0)
                body.fill()

                let shackle = NSBezierPath()
                shackle.lineWidth = 1.8
                shackle.lineCapStyle = .round
                shackle.move(to: NSPoint(x: 5.5, y: 10.5))
                shackle.line(to: NSPoint(x: 5.5, y: 12.8))
                shackle.curve(
                    to: NSPoint(x: 12.5, y: 12.8),
                    controlPoint1: NSPoint(x: 5.5, y: 16.0),
                    controlPoint2: NSPoint(x: 12.5, y: 16.0)
                )
                shackle.line(to: NSPoint(x: 12.5, y: 12.2))
                shackle.stroke()

            case .off:
                let body = NSBezierPath(roundedRect: NSRect(x: 3.5, y: 2.0, width: 11.0, height: 8.5), xRadius: 2.0, yRadius: 2.0)
                body.fill()

                let shackle = NSBezierPath()
                shackle.lineWidth = 1.8
                shackle.lineCapStyle = .round
                shackle.move(to: NSPoint(x: 5.5, y: 10.5))
                shackle.line(to: NSPoint(x: 5.5, y: 12.8))
                shackle.curve(
                    to: NSPoint(x: 12.5, y: 12.8),
                    controlPoint1: NSPoint(x: 5.5, y: 16.0),
                    controlPoint2: NSPoint(x: 12.5, y: 16.0)
                )
                shackle.line(to: NSPoint(x: 12.5, y: 10.5))
                shackle.stroke()
            }

            return true
        }
        image.isTemplate = false
        return image
    }

    private static func fallbackSymbol(for kind: Kind, height: CGFloat, tint: NSColor?) -> NSImage {
        let name: String
        switch kind {
        case .camera: name = "camera"
        case .translate: name = "character.bubble"
        case .download: name = "arrow.down.to.line"
        case .chevron: name = "chevron.down"
        case .gear: name = "gearshape"
        }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
        img.size = NSSize(width: height, height: height)
        if let tint {
            img.isTemplate = true
            let tinted = NSImage(size: img.size, flipped: false) { rect in
                tint.set()
                img.draw(in: rect)
                rect.fill(using: .sourceAtop)
                return true
            }
            return tinted
        }
        return img
    }
}
