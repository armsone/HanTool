// 웹 앱의 아이콘 만들기·바꾸기와 로컬 서명. 한툴(설치)과 웹 앱 실행기(설치 뒤 변경)가 같은 코드를 쓴다.
import AppKit
import ImageIO
import UniformTypeIdentifiers

enum WebAppIcon {
    struct Failure: LocalizedError {
        let message: String
        var exists = false
        var errorDescription: String? { message }
    }

    /// 크기를 확인한 뒤에만 그림을 푼다(지나치게 큰 그림은 거부).
    static func image(from data: Data) -> NSImage? {
        guard data.count <= 4 * 1024 * 1024, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var best: (index: Int, width: Int)?
        for i in 0..<min(CGImageSourceGetCount(source), 24) {
            guard let p = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
                  w > 0, h > 0, w <= 4096, h <= 4096 else { continue }
            if w > (best?.width ?? 0) { best = (i, w) }
        }
        guard let pick = best, let cg = CGImageSourceCreateImageAtIndex(source, pick.index, nil) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    /// 웹 앱 아이콘에 겹치는 한툴의 실제 앱 아이콘. 실행기에서는 설치된 한툴에서 읽는다.
    private static func hostIcon() -> NSImage? {
        let id = "com.local.screentranslator"
        let app = Bundle.main.bundleIdentifier == id ? Bundle.main.bundleURL : NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        return app.flatMap { NSImage(contentsOf: $0.appendingPathComponent("Contents/Resources/AppIcon.icns")) }
    }

    static func write(_ image: NSImage, to url: URL) throws {
        let failed = Failure(message: "아이콘을 만들지 못했습니다.")
        let sizes = [16, 32, 128, 256, 512, 1024]
        guard let badge = hostIcon() else { throw failed }
        guard let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString, sizes.count, nil) else { throw failed }
        for size in sizes {
            guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw failed }
            context.interpolationQuality = .high
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            let s = image.size
            let scale = min(CGFloat(size) / max(s.width, 1), CGFloat(size) / max(s.height, 1))
            let fit = NSRect(x: (CGFloat(size) - s.width * scale) / 2, y: (CGFloat(size) - s.height * scale) / 2,
                             width: s.width * scale, height: s.height * scale)
            image.draw(in: fit, from: .zero, operation: .sourceOver, fraction: 1)
            // 오른쪽 아래(원점은 왼쪽 아래)에 한툴 아이콘을 가로·세로 1/3 크기로 겹친다.
            let side = CGFloat(size) / 3
            badge.draw(in: NSRect(x: CGFloat(size) - side, y: 0, width: side, height: side), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            guard let bitmap = context.makeImage() else { throw failed }
            CGImageDestinationAddImage(out, bitmap, nil)
        }
        guard CGImageDestinationFinalize(out) else { throw failed }
    }

    /// 이 Mac에서만 쓰는 임시(ad-hoc) 서명. 식별자는 앱의 Info.plist에서 온다.
    static func sign(_ app: URL) throws {
        for arguments in [["--force", "--sign", "-", "--options", "runtime", app.path], ["--verify", "--strict", app.path]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure(message: "만든 앱에 서명하지 못했습니다.") }
        }
    }

    /// 설치된 웹 앱의 아이콘만 바꾼다. 사본에서 바꾸고 서명을 확인한 뒤 Contents 폴더를 한 번에 맞바꾼다.
    /// 앱 폴더·식별자는 그대로라 로그인, 창 크기, 시작 주소, Dock 항목이 유지된다. 실패하면 기존 앱은 바뀌지 않는다.
    /// check: 사본을 고치기 전과 맞바꾸기 직전에 대상을 확인한다. displaced: 맞바뀌어 나온 원래 Contents가 그 대상이 맞는지 본다.
    static func replace(_ image: NSImage, in app: URL, check: (_ copy: URL) throws -> Void = { _ in },
                        displaced: (_ contents: URL) -> Bool = { _ in true }) throws {
        let fm = FileManager.default
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        var keepStaging = false
        defer { if !keepStaging { try? fm.removeItem(at: staging) } }
        let copy = staging.appendingPathComponent(app.lastPathComponent, isDirectory: true)
        try fm.copyItem(at: app, to: copy)
        try check(copy)
        let original = copy.appendingPathComponent("Contents", isDirectory: true)
        let current = app.appendingPathComponent("Contents", isDirectory: true)
        try write(image, to: copy.appendingPathComponent("Contents/Resources/AppIcon.icns"))
        try sign(copy)
        try check(app)
        guard renamex_np(original.path, current.path, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure(message: "아이콘을 바꾸지 못했습니다. (\(String(cString: strerror(errno))))")
        }
        guard displaced(original) else {
            keepStaging = renamex_np(original.path, current.path, UInt32(RENAME_SWAP)) != 0
            throw Failure(message: keepStaging ? "바꾸는 동안 앱이 달라졌습니다. 원래 내용은 다음 위치에 남겨 두었습니다.\n\(original.path)"
                          : "바꾸는 동안 앱이 달라져 아이콘을 바꾸지 않았습니다.")
        }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: app.path)
        LSRegisterURL(app as CFURL, true)
    }
}
