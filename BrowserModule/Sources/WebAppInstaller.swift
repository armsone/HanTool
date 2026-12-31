// "앱으로 설치": 지금 보는 웹 주소를 독립 실행되는 Mac .app으로 만든다(실행기 원본: WebAppRunner/main.swift).
// 기존 파일·앱은 절대 덮어쓰지 않는다. 한툴의 쿠키·로그인 정보는 복사하지 않는다.
import AppKit
import WebKit
import UniformTypeIdentifiers

enum WebAppInstaller {
    typealias Failure = WebAppIcon.Failure

    static let identifierPrefix = "com.hantool.webapp."
    /// 설치된 앱의 실행기 세대. WebAppRunner/main.swift 의 동작을 바꾸면 올려야 기존 앱이 업그레이드된다.
    static let runnerVersion = 3
    static let runnerVersionKey = "HanToolRunnerVersion"

    /// 파일 이름으로 안전한 앱 이름. 경로 구분자·제어 문자·방향 바꿈 문자·앞의 점을 없앤다.
    static func sanitizedName(_ raw: String) -> String {
        let banned = CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.newlines)
        var name = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            !banned.contains($0) && $0.properties.generalCategory != .format
        }))
        name = name.trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        name = String(name.prefix(60))
        while name.utf8.count > 180 { name.removeLast() }
        return name.trimmingCharacters(in: .whitespaces)
    }

    /// 저장해도 되는 시작 주소. 일반 경로·검색 값·화면용 해시는 그대로 두고 로그인·일회용 인증 값만 뺀다.
    /// nil = 주소 자체가 일회용 링크(비밀번호 재설정 등)라 저장하면 안 되는 경우.
    static func safeAddress(_ raw: String) -> String? {
        guard var parts = URLComponents(string: raw) else { return nil }
        let path = parts.path
        if path.range(of: "(?i)(reset|recover|verify|confirm|activate|magic|invit|one[-_]?time|passw)", options: .regularExpression) != nil,
           path.split(separator: "/").contains(where: { looksSecret(String($0), atLeast: 20) }) { return nil }
        if let query = parts.percentEncodedQuery {
            let kept = withoutSecrets(query)
            parts.percentEncodedQuery = kept.isEmpty ? nil : kept
        }
        if let fragment = parts.percentEncodedFragment {
            if let mark = fragment.firstIndex(of: "?") {
                let kept = withoutSecrets(String(fragment[fragment.index(after: mark)...]))
                parts.percentEncodedFragment = String(fragment[..<mark]) + (kept.isEmpty ? "" : "?" + kept)
            } else if fragment.contains("=") {
                let kept = withoutSecrets(fragment)
                parts.percentEncodedFragment = kept.isEmpty ? nil : kept
            }
        }
        return parts.string
    }

    private static func looksSecret(_ value: String, atLeast: Int) -> Bool {
        value.count >= atLeast && value.contains(where: { $0.isNumber }) && value.contains(where: { $0.isLetter })
    }

    private static func withoutSecrets(_ query: String) -> String {
        query.split(separator: "&", omittingEmptySubsequences: true).filter { item in
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let name = (pair[0].removingPercentEncoding ?? pair[0]).lowercased()
            let value = pair.count > 1 ? (pair[1].removingPercentEncoding ?? pair[1]) : ""
            let always = "(token|secret|passw|^pwd$|^pw$|session|signature|^sig|^x-amz|^x-goog|auth|credential|jwt|^otp$|ticket|api[-_]?key|^hdn|^hmac|^saml|assertion)"
            if name.range(of: always, options: .regularExpression) != nil { return false }
            // 흔한 게시판 이름(code, sid, key …)은 값이 인증 값처럼 길 때만 뺀다.
            if ["code", "state", "key", "sid", "nonce"].contains(name), looksSecret(value, atLeast: 12) { return false }
            return !value.hasPrefix("eyJ") && value.range(of: "(?i)(token|passw|secret|session)[a-z_]*=", options: .regularExpression) == nil
        }.joined(separator: "&")
    }

    static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HanToolWebApps", isDirectory: true)
    }

    /// 응용 프로그램 폴더. 쓸 수 없는 계정이면 사용자 응용 프로그램 폴더를 쓴다.
    static var applicationsDirectory: URL {
        if FileManager.default.isWritableFile(atPath: "/Applications") { return URL(fileURLWithPath: "/Applications", isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
    }

    static var runnerURL: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/HanToolWebAppRunner") }

    @MainActor @discardableResult
    static func install(name rawName: String, url rawURL: String, icon: NSImage, runner: URL = runnerURL,
                        destination: URL = applicationsDirectory, support: URL = supportDirectory,
                        separateAccount: Bool = false) throws -> URL {
        let fm = FileManager.default
        let name = sanitizedName(rawName)
        guard !name.isEmpty else { throw Failure(message: "앱 이름을 입력해 주세요.") }
        guard let url = BrowserPreferences.validateWebURL(rawURL) else {
            throw Failure(message: "http·https 주소만 앱으로 설치할 수 있습니다. 주소에 사용자 이름이나 암호가 들어 있으면 설치하지 않습니다.")
        }
        guard let saved = safeAddress(url) else {
            throw Failure(message: "비밀번호 재설정·초대 같은 일회용 주소는 저장하지 않습니다. 사이트 첫 화면이나 원하는 게시판으로 이동한 뒤 다시 설치해 주세요.")
        }
        guard fm.isExecutableFile(atPath: runner.path) else { throw Failure(message: "한툴에 포함된 실행기를 찾을 수 없습니다.") }
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let target = destination.appendingPathComponent(name + ".app", isDirectory: true)
        let taken = Failure(message: "같은 이름의 앱이나 파일이 이미 있습니다. 다른 이름을 입력해 주세요.", exists: true)
        if (try? fm.attributesOfItem(atPath: target.path)) != nil { throw taken }

        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? fm.removeItem(at: staging) }
        let app = staging.appendingPathComponent(name + ".app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let executable = macOS.appendingPathComponent("webapp")
        try Data(contentsOf: runner).write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try WebAppIcon.write(icon, to: resources.appendingPathComponent("AppIcon.icns"))

        let id = UUID().uuidString
        let plist: [String: Any] = [
            "CFBundleIdentifier": identifierPrefix + id, "CFBundleName": name, "CFBundleDisplayName": name,
            "CFBundleExecutable": "webapp", "CFBundleIconFile": "AppIcon", "CFBundlePackageType": "APPL",
            "CFBundleInfoDictionaryVersion": "6.0", runnerVersionKey: runnerVersion, "CFBundleShortVersionString": "1.0", "CFBundleVersion": String(runnerVersion),
            "LSMinimumSystemVersion": "15.4", "NSHighResolutionCapable": true, "NSPrincipalClass": "NSApplication",
            "NSAppTransportSecurity": ["NSAllowsArbitraryLoadsInWebContent": true, "NSAllowsLocalNetworking": true],
            "NSLocalNetworkUsageDescription": "집이나 사무실 안의 서버(NAS 등)에 있는 웹페이지를 열기 위해 사용합니다.",
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try WebAppIcon.sign(app)

        try fm.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let configURL = support.appendingPathComponent(id + ".json")
        let config = try JSONSerialization.data(withJSONObject: ["name": name, "url": saved,
                                                                  "account": separateAccount ? "separate" : "shared"])
        guard fm.createFile(atPath: configURL.path, contents: config, attributes: [.posixPermissions: 0o600]) else {
            throw Failure(message: "웹 앱 설정을 저장하지 못했습니다.")
        }
        // 이미 있으면 실패하는 이동: 그 사이에 생긴 같은 이름의 항목도 덮어쓰지 않는다.
        guard renamex_np(app.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            try? fm.removeItem(at: configURL)
            if code == EEXIST { throw taken }
            throw Failure(message: "응용 프로그램 폴더에 설치하지 못했습니다. (\(String(cString: strerror(code))))")
        }
        return target
    }

    /// 사이트 아이콘이 없을 때의 글자 아이콘.
    static func letterIcon(_ name: String) -> NSImage {
        NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
            NSColor.systemIndigo.setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: 40, dy: 40), xRadius: 96, yRadius: 96).fill()
            let letter = String(name.prefix(1)).uppercased() as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 260, weight: .bold), .foregroundColor: NSColor.white]
            let size = letter.size(withAttributes: attributes)
            letter.draw(at: NSPoint(x: (rect.width - size.width) / 2, y: (rect.height - size.height) / 2), withAttributes: attributes)
            return true
        }
    }

    // MARK: - Page metadata

    private struct Candidate { let url: URL; let size: Int }

    /// 로그인 정보 없이(쿠키·저장 암호 미사용) 공개 아이콘·manifest만 받는다.
    private static func fetch(_ url: URL) async -> Data? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.user == nil else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (bytes, response) = try? await session.bytes(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= 4 * 1024 * 1024 else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > 4 * 1024 * 1024 { return nil }
            }
        } catch { return nil }
        return data
    }

    private static func largest(_ sizes: String?) -> Int {
        (sizes ?? "").split(separator: " ").compactMap { Int($0.lowercased().split(separator: "x").first ?? "") }.max() ?? 0
    }

    private static let metadataScript = """
    JSON.stringify({
      title: document.title || "",
      manifest: (document.querySelector('link[rel="manifest"]') || {}).href || "",
      icons: Array.from(document.querySelectorAll('link[rel~="icon"], link[rel^="apple-touch-icon"]')).slice(0, 20)
        .map(function (l) { return { href: l.href || "", sizes: l.getAttribute("sizes") || "", rel: l.rel || "" }; })
    })
    """

    /// 자동 이름과 아이콘. manifest가 있는 설치 지원 사이트는 그 이름, 그 밖에는 페이지 제목.
    @MainActor
    static func metadata(of webView: WKWebView, url: URL) async -> (name: String, icon: NSImage?) {
        let raw = try? await webView.evaluateJavaScript(metadataScript, in: nil, contentWorld: .defaultClient)
        let page = (raw as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        var name = page["title"] as? String ?? ""
        var candidates: [Candidate] = []
        if let link = page["manifest"] as? String, let manifestURL = URL(string: link), let data = await fetch(manifestURL),
           let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let n = (manifest["short_name"] as? String) ?? (manifest["name"] as? String), !sanitizedName(n).isEmpty { name = n }
            for icon in (manifest["icons"] as? [[String: Any]] ?? []).prefix(20) {
                if let src = icon["src"] as? String, let u = URL(string: src, relativeTo: manifestURL)?.absoluteURL,
                   (icon["purpose"] as? String)?.contains("monochrome") != true {
                    candidates.append(Candidate(url: u, size: largest(icon["sizes"] as? String)))
                }
            }
        }
        for icon in page["icons"] as? [[String: Any]] ?? [] {
            if let href = icon["href"] as? String, let u = URL(string: href) {
                let touch = (icon["rel"] as? String)?.hasPrefix("apple-touch-icon") == true
                candidates.append(Candidate(url: u, size: max(largest(icon["sizes"] as? String), touch ? 180 : 32)))
            }
        }
        var ordered = candidates.sorted { $0.size > $1.size }.map { $0.url }
        if let favicon = URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL { ordered = Array(ordered.prefix(3)) + [favicon] }
        var image: NSImage?
        for candidate in ordered {
            if let data = await fetch(candidate), let decoded = WebAppIcon.image(from: data) { image = decoded; break }
        }
        let clean = name.contains("@") ? "" : sanitizedName(name)   // 메일 주소가 파일 이름에 남지 않게 한다.
        return (clean.isEmpty ? sanitizedName(url.host ?? "웹 앱") : clean, image)
    }

    // MARK: - UI

    private final class IconPicker: NSObject {
        let preview = NSImageView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        var chosen: NSImage?

        @objc func pick() {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
            guard let image = WebAppIcon.image(from: data) else { return NSSound.beep() }
            chosen = image
            preview.image = image
        }
    }

    @MainActor private static var presenting = false

    /// 이름·아이콘을 확인받아 설치한다. 같은 이름이 있으면 덮어쓰지 않고 다시 묻는다.
    @MainActor
    static func present(webView: WKWebView, url: URL) async {
        guard !presenting else { return }
        presenting = true
        defer { presenting = false }
        let address = url.absoluteString
        guard let saved = safeAddress(address) else {
            let refused = NSAlert()
            refused.messageText = "이 주소는 앱으로 설치할 수 없습니다"
            refused.informativeText = "비밀번호 재설정·초대 같은 일회용 주소로 보여 저장하지 않습니다. 사이트 첫 화면이나 원하는 게시판으로 이동한 뒤 다시 설치해 주세요."
            refused.runModal()
            return
        }
        let meta = await metadata(of: webView, url: url)
        var name = meta.name
        let picker = IconPicker()
        var problem: String?
        let separate = NSButton(checkboxWithTitle: "별도 계정 사용 (한툴 기능이 없는 기본 창)", target: nil, action: nil)
        while true {
            let alert = NSAlert()
            alert.messageText = "앱으로 설치"
            alert.informativeText = (problem.map { $0 + "\n\n" } ?? "")
                + "이 페이지를 독립된 Mac 앱으로 설치합니다. 한툴의 로그인·설정과 브라우저 기능을 함께 쓰는 전용 창으로 열립니다.\n\n시작 주소: \(saved.count > 200 ? String(saved.prefix(200)) + "…" : saved)"
                + (saved == address ? "" : "\n(로그인·인증 정보로 보이는 부분은 저장하지 않습니다.)")
            picker.preview.image = picker.chosen ?? meta.icon ?? letterIcon(name)
            picker.preview.imageScaling = .scaleProportionallyUpOrDown
            picker.preview.frame = NSRect(x: 0, y: 28, width: 64, height: 64)
            let field = NSTextField(frame: NSRect(x: 76, y: 64, width: 264, height: 24))
            field.stringValue = name
            field.setAccessibilityLabel("앱 이름")
            let button = NSButton(title: "아이콘 바꾸기…", target: picker, action: #selector(IconPicker.pick))
            button.frame = NSRect(x: 72, y: 28, width: 140, height: 28)
            separate.frame = NSRect(x: 0, y: 0, width: 340, height: 20)
            let box = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 92))
            box.addSubview(picker.preview)
            box.addSubview(field)
            box.addSubview(button)
            box.addSubview(separate)
            alert.accessoryView = box
            alert.addButton(withTitle: "설치")
            alert.addButton(withTitle: "취소")
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            name = field.stringValue
            do {
                let app = try install(name: name, url: address, icon: picker.chosen ?? meta.icon ?? letterIcon(sanitizedName(name)),
                                      separateAccount: separate.state == .on)
                finished(app)
                return
            } catch let failure as Failure where failure.exists || sanitizedName(name).isEmpty {
                problem = failure.message
            } catch {
                let failed = NSAlert()
                failed.messageText = "설치하지 못했습니다"
                failed.informativeText = error.localizedDescription
                failed.runModal()
                return
            }
        }
    }

    @MainActor
    private static func finished(_ app: URL) {
        let alert = NSAlert()
        alert.messageText = "‘\(app.deletingPathExtension().lastPathComponent)’ 앱을 설치했습니다"
        alert.informativeText = "\(app.deletingLastPathComponent().path) 에 있습니다. 아이콘은 그 앱의 메뉴 ‘아이콘 변경…’에서 언제든 바꿀 수 있습니다. Dock에 두려면 앱을 연 뒤 Dock 아이콘을 오른쪽 클릭해 ‘옵션 → Dock에 유지’를 선택하거나, Finder에서 Dock으로 끌어 놓으세요."
        alert.addButton(withTitle: "열기")
        alert.addButton(withTitle: "Finder에서 보기")
        alert.addButton(withTitle: "닫기")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        case .alertSecondButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([app])
        default:
            break
        }
    }
}
