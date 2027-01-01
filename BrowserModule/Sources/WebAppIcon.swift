// 웹 앱의 아이콘 만들기·바꾸기와 로컬 서명. 한툴(설치)과 웹 앱 실행기(설치 뒤 변경)가 같은 코드를 쓴다.
import AppKit
import ImageIO
import UniformTypeIdentifiers
import WebKit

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

/// 한툴 브라우저와 별도 웹 앱 실행기가 함께 쓰는 영상 재생 스크립트. 이 파일만 두 모듈에 함께 컴파일되므로
/// 여기에 두면 브라우저와 WebAppRunner가 같은 사용자 스크립트·같은 동작을 공유한다.
enum WebVideoPlayback {
    /// 영상 위에서만 동작하는 격리된 JavaScript 세계.
    static let world = WKContentWorld.world(name: "HanToolVideoPlayback")
    private static let script = #"""
    (function () {
        'use strict';

        var VERSION = '1.1';
        var MAX_SCALE = 4;

        var playback = window.hanVideoPlayback || {};
        window.hanVideoPlayback = playback;
        window.__hanVideo = playback;
        playback.version = VERSION;
        if (playback.ready) return;
        playback.ready = true;

        // 확대·이동은 네이티브 트랙패드 이벤트만 처리한다. 여기서는 포인터 아래 영상을 알려 주고 변환만 적용한다.
        var token = String(Date.now()) + String(Math.random());
        var pointer = null;
        var reported = '';

        function clamp(value, minimum, maximum) {
            return Math.min(maximum, Math.max(minimum, value));
        }

        // 플레이어가 영상 위에 컨트롤 층을 덮어도 찾을 수 있게 좌표로 판단한다.
        function videoAtPointer() {
            if (!pointer) return null;
            var videos = document.querySelectorAll('video');
            for (var i = videos.length - 1; i >= 0; i -= 1) {
                var rect = videos[i].getBoundingClientRect();
                if (rect.width > 0 && rect.height > 0 && pointer.x >= rect.left && pointer.x <= rect.right
                    && pointer.y >= rect.top && pointer.y <= rect.bottom) return videos[i];
            }
            return null;
        }

        function report() {
            var video = videoAtPointer();
            var over = !!video;
            var zoomed = over && (video.__hanVideoScale || 1) > 1.001;
            var state = over + ':' + zoomed;
            if (state === reported || (!reported && !over)) return;
            reported = state;
            try { window.webkit.messageHandlers.hanVideoPointer.postMessage({ token: token, over: over, zoomed: zoomed }); } catch (error) {}
        }

        function apply(video, scale, x, y) {
            // 전체화면의 transform 초기화 규칙에 덮이지 않도록 개별 속성을 쓴다.
            if (scale <= 1.001) {
                scale = 1;
                x = 0;
                y = 0;
                video.style.translate = '';
                video.style.scale = '';
            } else {
                var maxX = (video.offsetWidth * (scale - 1)) / 2;
                var maxY = (video.offsetHeight * (scale - 1)) / 2;
                x = clamp(x, -maxX, maxX);
                y = clamp(y, -maxY, maxY);
                video.style.translate = x + 'px ' + y + 'px';
                video.style.scale = String(scale);
            }
            video.__hanVideoScale = scale;
            video.__hanVideoTranslate = { x: x, y: y };
        }

        playback.trackpad = function (magnification, dx, dy) {
            var video = videoAtPointer();
            if (!video) { report(); return false; }
            var current = video.__hanVideoScale || 1;
            var translation = video.__hanVideoTranslate || { x: 0, y: 0 };
            var next = clamp(current * (1 + magnification), 1, MAX_SCALE);
            var x = translation.x + dx;
            var y = translation.y + dy;
            if (next !== current) {
                var rect = video.getBoundingClientRect();
                var ratio = next / current;
                x = ratio * x + (1 - ratio) * (pointer.x - (rect.left + rect.width / 2 - translation.x));
                y = ratio * y + (1 - ratio) * (pointer.y - (rect.top + rect.height / 2 - translation.y));
            }
            apply(video, next, x, y);
            report();
            return true;
        };

        document.addEventListener('mousemove', function (event) {
            pointer = { x: event.clientX, y: event.clientY };
            report();
        }, true);
        function leave() { pointer = null; report(); }
        document.addEventListener('mouseout', function (event) {
            if (!event.relatedTarget) leave();
        }, true);
        document.addEventListener('mouseover', function (event) {
            if (event.target && /^I?FRAME$/.test(event.target.tagName)) leave();
        }, true);
        window.addEventListener('pagehide', leave);
        window.addEventListener('scroll', report, true);
    })();
    """#

    /// 사용자 스크립트가 붙기 전의 설정에도 요소 전체화면을 켜고, 이후 모든 프레임에 공통 스크립트를 한 번만 넣는다.
    /// 이미 붙어 있어도 안전하게 반복 호출할 수 있다.
    static func prepare(_ configuration: WKWebViewConfiguration) {
        MainActor.assumeIsolated { WebVideoTrackpad.shared.attach(to: configuration.userContentController) }
        configuration.preferences.isElementFullscreenEnabled = true
        let controller = configuration.userContentController
        if !controller.userScripts.contains(where: { $0.source == script }) {
            controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                                   forMainFrameOnly: false, in: world))
        }
    }
}

/// 영상 확대·이동은 트랙패드 입력만 받는다. 웹의 wheel 이벤트는 마우스 휠과 구분할 수 없어 NSEvent에서 판별한다.
@MainActor
private final class WebVideoTrackpad: NSObject, WKScriptMessageHandler {
    static let shared = WebVideoTrackpad()
    private static let name = "hanVideoPointer"

    /// 포인터 아래에 영상이 있다고 알린 프레임.
    private final class Target {
        let token: String
        let frame: WKFrameInfo
        let zoomed: Bool
        init(token: String, frame: WKFrameInfo, zoomed: Bool) {
            self.token = token
            self.frame = frame
            self.zoomed = zoomed
        }
    }

    private let targets = NSMapTable<WKWebView, Target>.weakToStrongObjects()
    private var monitor: Any?

    func attach(to controller: WKUserContentController) {
        controller.removeScriptMessageHandler(forName: Self.name, contentWorld: WebVideoPlayback.world)
        controller.add(self, contentWorld: WebVideoPlayback.world, name: Self.name)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.magnify, .scrollWheel]) { event in
            let window = event.window
            let location = event.locationInWindow
            let isScroll = event.type == .scrollWheel
            var magnification: CGFloat = 0
            var delta = CGSize.zero
            if isScroll {
                // 일반 마우스 휠(정밀하지 않거나 phase가 없음)과 ⌘·⌃ 스크롤은 그대로 웹에 보낸다.
                guard event.hasPreciseScrollingDeltas, !event.phase.isEmpty || !event.momentumPhase.isEmpty,
                      event.modifierFlags.intersection([.command, .control]).isEmpty else { return event }
                delta = CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY)
            } else {
                magnification = event.magnification
            }
            let handled = MainActor.assumeIsolated {
                WebVideoTrackpad.shared.handle(window: window, location: location, magnification: magnification,
                                               delta: delta, isScroll: isScroll)
            }
            return handled ? nil : event
        }
    }

    private func handle(window: NSWindow?, location: NSPoint, magnification: CGFloat, delta: CGSize, isScroll: Bool) -> Bool {
        guard let content = window?.contentView else { return false }
        var view = content.hitTest(content.superview?.convert(location, from: nil) ?? location)
        while let current = view, !(current is WKWebView) { view = current.superview }
        guard let webView = view as? WKWebView, let target = targets.object(forKey: webView),
              !isScroll || target.zoomed else { return false }
        webView.callAsyncJavaScript("return window.__hanVideo ? window.__hanVideo.trackpad(m, x, y) : false;",
                                    arguments: ["m": Double(magnification), "x": Double(delta.width), "y": Double(delta.height)],
                                    in: target.frame, in: WebVideoPlayback.world) { [weak self, weak webView] result in
            // 이동한 페이지 등 영상이 더는 없으면 기록을 지워 다음 입력을 가로채지 않는다.
            if case .success(let value) = result, value as? Bool == true { return }
            guard let self, let webView, self.targets.object(forKey: webView) === target else { return }
            self.targets.removeObject(forKey: webView)
        }
        return true
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView = message.webView, let body = message.body as? [String: Any],
              let token = body["token"] as? String else { return }
        if body["over"] as? Bool == true {
            targets.setObject(Target(token: token, frame: message.frameInfo, zoomed: body["zoomed"] as? Bool == true), forKey: webView)
        } else if targets.object(forKey: webView)?.token == token {
            targets.removeObject(forKey: webView)
        }
    }
}
